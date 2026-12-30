from __future__ import annotations

import os
import queue
import re
import signal
import subprocess
import tempfile
import threading
import time
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Iterator, Optional, Sequence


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
# How often a wait for the next output line wakes up. Windows delivers Ctrl-C only then.
LINE_WAIT_SECONDS = 0.5

# Programs that run right now, in any thread, for ``end_running_processes``.
_running: "set[subprocess.Popen]" = set()
_running_lock = threading.Lock()


def run_limited_process(
    args: Sequence[str],
    *,
    timeout_seconds: Optional[float],
    stdout_limit_bytes: int = 1_048_576,
    stderr_limit_bytes: int = 65_536,
    cwd: Optional[Path] = None,
    stderr_pattern: Optional["re.Pattern[str]"] = None,
    on_stdout_line: Optional[Callable[[str], None]] = None,
) -> LimitedProcessResult:
    """Run a program with bounded output.

    ``stderr_matches`` holds the lines of the whole error output that begin with
    ``stderr_pattern``, also those that ``stderr_limit_bytes`` leaves out.
    ``on_stdout_line`` gets every line of the standard output while the program
    runs; the result then holds no ``stdout``.
    """
    argv = tuple(str(item) for item in args)
    with tempfile.TemporaryFile() as stdout_file, tempfile.TemporaryFile() as stderr_file:
        process = subprocess.Popen(
            argv,
            cwd=str(cwd) if cwd else None,
            stdin=subprocess.DEVNULL,
            stdout=stdout_file if on_stdout_line is None else subprocess.PIPE,
            stderr=stderr_file,
            close_fds=os.name != "nt",
            # Coloured lines would hide the errors in FFmpeg's log.
            env={key: value for key, value in os.environ.items() if key != "AV_LOG_FORCE_COLOR"},
        )
        try:
            with _running_lock:
                _running.add(process)
            if on_stdout_line is None:
                returncode = process.wait(timeout=timeout_seconds)
            else:
                returncode = _wait_and_pass_lines(process, on_stdout_line, timeout_seconds)
        except subprocess.TimeoutExpired as exc:
            _end_process(process)
            raise LimitedProcessTimeout(f"Timed out after {timeout_seconds:.1f}s: {_safe_command(argv)}") from exc
        except BaseException:
            _end_process(process)
            raise
        finally:
            with _running_lock:
                _running.discard(process)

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


def _wait_and_pass_lines(
    process: subprocess.Popen, on_line: Callable[[str], None], timeout_seconds: Optional[float]
) -> int:
    """Wait for the program and hand its output lines over in the calling thread."""
    lines: "queue.Queue[Optional[bytes]]" = queue.Queue()
    output = process.stdout
    assert output is not None

    def read() -> None:
        with output:
            for line in iter(lambda: output.readline(STDERR_LINE_BYTES), b""):
                lines.put(line)
        lines.put(None)

    threading.Thread(target=read, name="tescam-output", daemon=True).start()
    deadline = None if timeout_seconds is None else time.monotonic() + timeout_seconds
    while True:
        try:
            line = lines.get(timeout=LINE_WAIT_SECONDS)
        except queue.Empty:
            line = b""
        if line is None:
            break
        if line:
            on_line(_printable_text(line.strip()).strip())
        if deadline is not None and time.monotonic() >= deadline:
            raise subprocess.TimeoutExpired(process.args, timeout_seconds)
    return process.wait(timeout=None if deadline is None else max(0.0, deadline - time.monotonic()))


def end_running_processes() -> None:
    """Ask every running program to end, so that threads waiting for one can finish."""
    with _running_lock:
        running = list(_running)
    for process in running:
        try:
            process.terminate()
        except OSError:
            pass  # it has just ended


@contextmanager
def termination_as_interrupt() -> Iterator[None]:
    """Let SIGTERM and SIGHUP take the same way out as Ctrl-C.

    Their default ends Python at once, without cleaning up and without ending
    FFmpeg. A signal that is ignored, as under ``nohup``, stays ignored.
    """
    names = [getattr(signal, name) for name in ("SIGTERM", "SIGHUP") if hasattr(signal, name)]
    previous = {}

    def interrupt(_number, _frame) -> None:
        # A closing terminal and a shutdown send both. The second one must not
        # break into the cleanup that the first one started.
        for name in previous:
            signal.signal(name, signal.SIG_IGN)
        raise KeyboardInterrupt

    if threading.current_thread() is threading.main_thread():
        previous = {name: signal.getsignal(name) for name in names if signal.getsignal(name) is signal.SIG_DFL}
        for name in previous:
            signal.signal(name, interrupt)
    try:
        yield
    finally:
        for name, handler in previous.items():
            signal.signal(name, handler)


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


_CONTROL_TRANSLATION = {code: "?" for code in range(32) if code not in (9, 10)}


def _printable_text(raw: bytes) -> str:
    return raw.decode("utf-8", errors="replace").translate(_CONTROL_TRANSLATION)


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
