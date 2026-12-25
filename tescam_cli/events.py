from __future__ import annotations

"""Sentry / Saved event metadata (``event.json``) for the CLI.

Tesla writes an ``event.json`` next to the clips in each ``SentryClips`` and
``SavedClips`` event folder, recording the trigger moment, reason, and an
approximate location. The app already parses this; this module gives the CLI
the same view so it can list events and export a window centred on the actual
trigger rather than the folder start. Like the clip scan, it looks in every
folder below the source, skips hidden folders and follows no links.

Pure: this module only reads ``event.json`` files (no clip probing, no
rendering), so it stays on the planning side of the CLI's I/O boundary.
"""

import json
import math
import os
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Callable, Iterator, List, Optional

from .scanner import in_encrypted_folder

# Folders Tesla groups discrete events under. RecentClips is a continuous
# ring buffer with no per-event metadata, so it is intentionally excluded.
EVENT_CATEGORIES = ("SentryClips", "SavedClips")

# Largest ``event.json`` that is read, as in the app. A recorded one is well under 1 KB.
MAX_EVENT_FILE_BYTES = 64 * 1024

# Gets each folder or event file that could not be read, and why.
UnreadableCallback = Callable[[Path, str], None]

_EVENT_TIMESTAMP_FORMATS = (
    "%Y-%m-%dT%H:%M:%S",
    "%Y-%m-%d_%H-%M-%S",
    "%Y-%m-%dT%H:%M",
)


@dataclass(frozen=True)
class CamEvent:
    """One Sentry/Saved event, sourced from a folder's ``event.json``."""

    folder: Path
    category: str  # "SentryClips" | "SavedClips"
    timestamp: Optional[datetime]
    reason: Optional[str]
    city: Optional[str]
    street: Optional[str]
    latitude: Optional[float]
    longitude: Optional[float]

    @property
    def location(self) -> str:
        parts = [part for part in (self.city, self.street) if part]
        return ", ".join(parts)


def _parse_event_timestamp(raw: object) -> Optional[datetime]:
    if not isinstance(raw, str) or not raw.strip():
        return None
    value = raw.strip()
    for fmt in _EVENT_TIMESTAMP_FORMATS:
        try:
            return datetime.strptime(value, fmt)
        except ValueError:
            continue
    return None


def _parse_float(raw: object) -> Optional[float]:
    if raw is None:
        return None
    try:
        value = float(raw)
    except (TypeError, ValueError, OverflowError):
        return None
    return value if math.isfinite(value) else None


def _category(folder: Path, reason: Optional[str]) -> str:
    """The Tesla folder the event is in, else what its reason says (a copied event folder)."""
    for part in reversed(folder.parts):
        if part in EVENT_CATEGORIES:
            return part
    return "SentryClips" if (reason or "").startswith("sentry") else "SavedClips"


def _event_files(root: Path, on_unreadable: UnreadableCallback) -> Iterator[Path]:
    """Every ``event.json`` below ``root``, by the rules of the clip scan."""
    stack = [root]
    while stack:
        folder = stack.pop()
        try:
            entries = list(os.scandir(folder))
        except OSError as exc:
            on_unreadable(folder, exc.strerror or str(exc))
            continue
        for entry in entries:
            if entry.name.startswith("."):
                continue
            is_event = entry.name == "event.json"
            try:
                if entry.is_symlink():
                    if is_event:
                        on_unreadable(Path(entry.path), "it is a link, and links are not followed")
                elif entry.is_dir(follow_symlinks=False):
                    stack.append(Path(entry.path))
                elif is_event and entry.is_file(follow_symlinks=False):
                    yield Path(entry.path)
            except OSError as exc:
                if is_event:
                    on_unreadable(Path(entry.path), exc.strerror or str(exc))


def _read_event_json(event_file: Path) -> CamEvent:
    """Raises ``OSError``, ``ValueError`` or ``RecursionError`` for a file that cannot be used."""
    with event_file.open("rb") as handle:
        raw = handle.read(MAX_EVENT_FILE_BYTES + 1)
    if len(raw) > MAX_EVENT_FILE_BYTES:
        raise ValueError(f"it is larger than {MAX_EVENT_FILE_BYTES // 1024} KB")
    payload = json.loads(raw.decode("utf-8-sig"))
    if not isinstance(payload, dict):
        raise ValueError("it does not hold a JSON object")

    def _text(key: str) -> Optional[str]:
        value = payload.get(key)
        return value.strip() if isinstance(value, str) and value.strip() else None

    folder = event_file.parent
    return CamEvent(
        folder=folder,
        category=_category(folder, _text("reason")),
        timestamp=_parse_event_timestamp(payload.get("timestamp")),
        reason=_text("reason"),
        city=_text("city"),
        street=_text("street"),
        latitude=_parse_float(payload.get("est_lat")),
        longitude=_parse_float(payload.get("est_lon")),
    )


def scan_events(source_dir: Path, on_unreadable: Optional[UnreadableCallback] = None) -> List[CamEvent]:
    """Return all Sentry/Saved events under ``source_dir``, sorted by time.

    ``on_unreadable`` gets every folder and event file that had to be left out.
    Events without a parseable timestamp sort last (their folder name is used as
    a tiebreaker).
    """

    def report(path: Path, reason: str) -> None:
        if on_unreadable is not None:
            on_unreadable(path, reason)

    def report_content(path: Path, reason: str) -> None:
        # The car probably encrypted this file along with its clips, so it is not damage to warn about.
        if not in_encrypted_folder(path.parent.resolve()):
            report(path, reason)

    events: List[CamEvent] = []
    for event_file in _event_files(source_dir, report):
        try:
            events.append(_read_event_json(event_file))
        except OSError as exc:
            report(event_file, exc.strerror or str(exc))
        except RecursionError:
            report_content(event_file, "its JSON is nested too deeply")
        except ValueError as exc:
            report_content(event_file, str(exc))
    events.sort(
        key=lambda e: (
            e.timestamp is None,
            e.timestamp or datetime.max,
            e.folder.name,
            str(e.folder),
        )
    )
    return events
