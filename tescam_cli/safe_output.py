from __future__ import annotations

import ctypes
import errno
import os
import re
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path
from typing import Iterator, List, Sequence
from uuid import uuid4

from .models import OutputConflictPolicy
from .scanner import named_like_a_recording

WORKDIR_PREFIX = "tescam_cli_"
_STAGED_NAME_RE = re.compile(r"\..+\.tescam-[0-9a-f]{32}(\.[^.]*)?")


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



def refuse_to_replace_recording(path: Path) -> None:
    """Stop when ``path`` exists under the name of a clip.

    A scan does not know every recording: it leaves out links, hidden files and
    cameras it cannot name.
    """
    if os.path.lexists(path) and named_like_a_recording(path):
        raise RuntimeError(f"The file has the name of a recording, so it is not replaced: {path}. Choose a new output path.")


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


def _staged_path(final_path: Path, suffix: str) -> Path:
    return final_path.parent / f".{final_path.name}.tescam-{uuid4().hex}{suffix}"


def _sync_file(path: Path) -> None:
    """Wait until the content of a file is on the disk."""
    with path.open("rb+") as handle:
        if sys.platform == "darwin":
            import fcntl

            try:
                # fsync alone leaves the data in the drive's own cache on macOS.
                fcntl.fcntl(handle.fileno(), fcntl.F_FULLFSYNC)
                return
            except OSError:
                pass  # network and some external volumes know only fsync
        try:
            os.fsync(handle.fileno())
        except OSError as exc:
            if exc.errno not in {errno.ENOSYS, errno.EINVAL, errno.ENOTSUP, errno.EOPNOTSUPP}:
                raise  # the data did not reach the disk


def _sync_folder(folder: Path) -> None:
    """Make a new name in a folder last, where the system allows it."""
    if os.name == "nt":
        return
    try:
        descriptor = os.open(folder, os.O_RDONLY)
    except OSError:
        return
    try:
        os.fsync(descriptor)
    except OSError:
        pass
    finally:
        os.close(descriptor)


def check_destination(final_path: Path, policy: OutputConflictPolicy, suffix: str = ".mp4") -> None:
    """Publish and remove a small file, so that a folder that cannot take the movie
    is found before the render and not after it."""
    folder = final_path.parent.resolve()
    final_path = folder / final_path.name
    staged, published = _staged_path(final_path, suffix), _staged_path(final_path, suffix)
    try:
        folder.mkdir(parents=True, exist_ok=True)
        try:
            staged.write_bytes(b"tescam")
            _sync_file(staged)
            if policy == OutputConflictPolicy.OVERWRITE:
                os.replace(staged, published)
                if os.name == "nt" and final_path.exists():
                    os.rename(final_path, final_path)  # fails while another program holds the file
            else:
                _publish_without_replacing(staged, published)
        finally:
            for path in (staged, published):
                path.unlink(missing_ok=True)
    except OSError as exc:
        raise RuntimeError(
            f"The movie could not be saved as {final_path} ({exc.strerror or exc}). "
            "Nothing was rendered. Choose another destination with -o."
        ) from exc


def find_leftovers(final_path: Path) -> List[Path]:
    """Unfinished movies next to the destination and temporary work directories.

    A run that was killed leaves them behind, but one that still runs has them too.
    """
    found: List[Path] = []
    for folder, matches in (
        (final_path.parent, lambda name: _STAGED_NAME_RE.fullmatch(name) is not None),
        (Path(tempfile.gettempdir()), lambda name: name.startswith(WORKDIR_PREFIX)),
    ):
        try:
            with os.scandir(folder) as entries:
                for entry in entries:
                    if matches(entry.name) and _is_own(entry):
                        found.append(Path(entry.path))
        except OSError:
            continue
    return sorted(found)


def _is_own(entry: "os.DirEntry[str]") -> bool:
    try:
        return not hasattr(os, "getuid") or entry.stat(follow_symlinks=False).st_uid == os.getuid()
    except OSError:
        return False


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
    temp_path = _staged_path(final_path, suffix)
    try:
        yield temp_path
        _sync_file(temp_path)
        for counter in range(1, 10_000):
            candidate = final_path if counter == 1 else final_path.with_name(
                f"{final_path.stem}-{counter}{final_path.suffix}"
            )
            if counter == 1 or policy != OutputConflictPolicy.UNIQUE:
                protect_sources(candidate, protected_sources)
            if policy == OutputConflictPolicy.OVERWRITE:
                refuse_to_replace_recording(candidate)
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
            _sync_folder(candidate.parent)
            break
        else:
            raise RuntimeError(f"Could not find an available output filename next to: {final_path}")
    finally:
        try:
            temp_path.unlink(missing_ok=True)
        except OSError:
            pass
