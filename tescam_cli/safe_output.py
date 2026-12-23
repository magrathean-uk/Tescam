from __future__ import annotations

import ctypes
import errno
import os
import sys
from contextlib import contextmanager
from pathlib import Path
from typing import Iterator, Sequence
from uuid import uuid4

from .models import OutputConflictPolicy


def protect_sources(path: Path, sources: Sequence[Path]) -> None:
    """Refuse a destination naming any recording, including filesystem aliases."""
    resolved = path.resolve()
    try:
        destination_stat = path.stat()
    except FileNotFoundError:
        destination_stat = None
    for source in sources:
        if resolved == source.resolve():
            raise RuntimeError(f"Output aliases a source recording: {path}")
        if destination_stat is not None:
            try:
                if os.path.samestat(destination_stat, source.stat()):
                    raise RuntimeError(f"Output aliases a source recording: {path}")
            except FileNotFoundError:
                pass



class _ExclusiveRenameUnsupported(RuntimeError):
    def __init__(self, destination: Path) -> None:
        super().__init__(f"Destination does not support safe non-overwriting publication: {destination}")


def _rename_without_replacing(source: Path, destination: Path) -> None:
    """Atomically move a staged file without replacing any directory entry."""
    if os.name == "nt":
        os.rename(source, destination)
        return

    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        rename = getattr(libc, "renamex_np", None)
        args = (os.fsencode(source), os.fsencode(destination), 0x00000004)  # RENAME_EXCL
    elif sys.platform.startswith("linux"):
        rename = getattr(libc, "renameat2", None)
        args = (-100, os.fsencode(source), -100, os.fsencode(destination), 1)  # AT_FDCWD, RENAME_NOREPLACE
    else:
        rename = None
    if rename is None:
        raise _ExclusiveRenameUnsupported(destination)
    if rename(*args) != 0:
        error = ctypes.get_errno()
        if error in {errno.ENOSYS, errno.EINVAL, errno.ENOTSUP, errno.EOPNOTSUPP}:
            raise _ExclusiveRenameUnsupported(destination)
        raise OSError(error, os.strerror(error), str(destination))


def _publish_by_reservation(source: Path, destination: Path) -> None:
    """Publish on file systems without hard links and exclusive rename (exFAT, FAT32).

    The exclusive create fails when the name is taken, so only the empty file made
    here is ever replaced.
    """
    try:
        os.close(os.open(destination, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o666))
        os.replace(source, destination)
    except FileExistsError:
        raise
    except BaseException:
        # An interrupt can arrive just after the replacement: then the staged file
        # is gone and the destination is the finished movie, which stays.
        if os.path.lexists(source) and os.path.lexists(destination) and os.lstat(destination).st_size == 0:
            os.unlink(destination)
        raise


def _publish_without_replacing(source: Path, destination: Path) -> None:
    if os.name == "nt":
        _rename_without_replacing(source, destination)
        return
    try:
        os.link(source, destination)
    except OSError as exc:
        if exc.errno not in {errno.EPERM, errno.EACCES, errno.ENOSYS, errno.EINVAL, errno.ENOTSUP, errno.EOPNOTSUPP}:
            raise
        try:
            _rename_without_replacing(source, destination)
        except _ExclusiveRenameUnsupported:
            _publish_by_reservation(source, destination)
    else:
        source.unlink()


@contextmanager
def atomic_output_target(
    final_path: Path,
    suffix: str = ".tmp",
    *,
    policy: OutputConflictPolicy = OutputConflictPolicy.OVERWRITE,
    protected_sources: Sequence[Path] = (),
    published: list[Path] | None = None,
    occupied: list[Path] | None = None,
) -> Iterator[Path]:
    """``occupied`` gets the names that were taken at publication: skipped ones, or the replaced one."""
    # Resolve the directory, but never follow the final component: in particular,
    # a dangling symlink must count as an occupied destination.
    final_path = final_path.parent.resolve() / final_path.name
    protect_sources(final_path, protected_sources)
    final_path.parent.mkdir(parents=True, exist_ok=True)
    temp_path = final_path.parent / f".{final_path.name}.tescam-{uuid4().hex}{suffix}"
    try:
        yield temp_path
        for counter in range(1, 10_000):
            candidate = final_path if counter == 1 else final_path.with_name(
                f"{final_path.stem}-{counter}{final_path.suffix}"
            )
            if counter == 1 or policy != OutputConflictPolicy.UNIQUE:
                protect_sources(candidate, protected_sources)
            if policy == OutputConflictPolicy.OVERWRITE:
                if occupied is not None and os.path.lexists(candidate):
                    occupied.append(candidate)
                os.replace(temp_path, candidate)
            else:
                try:
                    _publish_without_replacing(temp_path, candidate)
                except FileExistsError:
                    if policy == OutputConflictPolicy.UNIQUE:
                        if occupied is not None:
                            occupied.append(candidate)
                        continue
                    raise RuntimeError(f"Output file already exists: {candidate}")
            if published is not None:
                published.append(candidate)
            break
        else:
            raise RuntimeError(f"Could not find an available output filename next to: {final_path}")
    finally:
        try:
            temp_path.unlink(missing_ok=True)
        except OSError:
            pass
