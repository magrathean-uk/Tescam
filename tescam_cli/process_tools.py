from __future__ import annotations

import os
import re
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Optional, Sequence


@dataclass(frozen=True)
class LimitedProcessResult:
    args: tuple[str, ...]
    returncode: int
    stdout: str
    stderr: str
    stdout_truncated: bool
    stderr_truncated: bool
    stderr_matches: tuple[str, ...] = ()


class LimitedProcessTimeout(RuntimeError):
    pass


# How long a child may take to end after a polite request before it is killed.
TERMINATE_WAIT_SECONDS = 3.0
# Bytes kept from the beginning of an error output that exceeds its limit.
STDERR_HEAD_BYTES = 4096
# Matching lines kept from an error output, and the longest piece read as one line.
STDERR_MATCHES_KEPT = 1000
STDERR_LINE_BYTES = 16_384


def run_limited_process(
    args: Sequence[str],
    *,
    timeout_seconds: Optional[float],
    stdout_limit_bytes: int = 1_048_576,
    stderr_limit_bytes: int = 65_536,
    cwd: Optional[Path] = None,
    stderr_pattern: Optional["re.Pattern[str]"] = None,
) -> LimitedProcessResult:
    """Run a program with bounded output.

    ``stderr_matches`` holds the lines of the whole error output that begin with
    ``stderr_pattern``, also those that ``stderr_limit_bytes`` leaves out.
    """
    argv = tuple(str(item) for item in args)
    with tempfile.TemporaryFile() as stdout_file, tempfile.TemporaryFile() as stderr_file:
        process = subprocess.Popen(
            argv,
            cwd=str(cwd) if cwd else None,
            stdin=subprocess.DEVNULL,
            stdout=stdout_file,
            stderr=stderr_file,
            close_fds=os.name != "nt",
            # Coloured lines would hide the errors in FFmpeg's log.
            env={key: value for key, value in os.environ.items() if key != "AV_LOG_FORCE_COLOR"},
        )
        try:
            returncode = process.wait(timeout=timeout_seconds)
        except subprocess.TimeoutExpired as exc:
            _end_process(process)
            raise LimitedProcessTimeout(f"Timed out after {timeout_seconds:.1f}s: {_safe_command(argv)}") from exc
        except BaseException:
            _end_process(process)
            raise

        stdout, stdout_truncated = _read_limited_text(stdout_file, stdout_limit_bytes)
        stderr, stderr_truncated = _read_limited_error_text(stderr_file, stderr_limit_bytes)
        return LimitedProcessResult(
            args=argv,
            returncode=returncode,
            stdout=stdout,
            stderr=stderr,
            stdout_truncated=stdout_truncated,
            stderr_truncated=stderr_truncated,
            stderr_matches=_matching_lines(stderr_file, stderr_pattern) if stderr_pattern is not None else (),
        )


def _end_process(process: subprocess.Popen) -> None:
    """Stop the child and wait for it, also when a second interrupt arrives."""
    try:
        process.terminate()
        process.wait(timeout=TERMINATE_WAIT_SECONDS)
    except subprocess.TimeoutExpired:
        pass
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()


def _read_limited_text(handle, limit: int) -> tuple[str, bool]:
    handle.seek(0, os.SEEK_END)
    size = handle.tell()
    handle.seek(0)
    raw = handle.read(max(0, limit))
    return _printable_text(raw), size > limit


def _read_limited_error_text(handle, limit: int) -> tuple[str, bool]:
    """Like ``_read_limited_text``, but keeps a short beginning and the end.

    The reason of a failure comes last. FFmpeg separates its progress records by
    carriage returns, which count as line ends here.
    """
    limit = max(0, limit)
    handle.seek(0, os.SEEK_END)
    size = handle.tell()
    handle.seek(0)
    if size <= limit:
        raw = handle.read()
    else:
        head = handle.read(min(STDERR_HEAD_BYTES, limit // 4))
        tail_size = limit - len(head)
        handle.seek(size - tail_size)
        raw = head + f"\n[{size - limit} bytes left out]\n".encode("ascii") + handle.read(tail_size)
    return _printable_text(raw.replace(b"\r\n", b"\n").replace(b"\r", b"\n")), size > limit


def _matching_lines(handle, pattern: "re.Pattern[str]") -> tuple[str, ...]:
    handle.seek(0)
    found: list[str] = []
    while len(found) < STDERR_MATCHES_KEPT:
        raw = handle.readline(STDERR_LINE_BYTES)
        if not raw:
            break
        for line in _printable_text(raw.replace(b"\r", b"\n")).splitlines():
            if pattern.match(line):
                found.append(line)
    return tuple(found[:STDERR_MATCHES_KEPT])


def _printable_text(raw: bytes) -> str:
    text = raw.decode("utf-8", errors="replace")
    return "".join(ch if ch >= " " or ch in "\n\t" else "?" for ch in text)


def _safe_command(argv: Sequence[str], max_chars: int = 300) -> str:
    text = " ".join(str(part) for part in argv)
    text = "".join(ch if ch >= " " and ch != "\x7f" else "?" for ch in text)
    if len(text) > max_chars:
        return text[:max_chars] + "..."
    return text


def executable_regular_file(path: Path) -> bool:
    try:
        return path.is_file() and os.access(path, os.X_OK)
    except OSError:
        return False
