#!/usr/bin/env python3
"""Compare every ``expected_*`` block of the domain fixtures with the command line.

Prints the differences and exits with 1 when there are any. With ``--write`` it
also stores them: do that only after you have read them against
``docs/architecture/domain-contract.md``, because this script records whatever the
Python code does, right or wrong.

- ``expected_scan`` (per duplicate policy) from ``scan_manifest``
- ``expected_layout`` (per profile) from ``layout_manifest``
- ``expected_selection`` (per duplicate policy) from
  ``select_in_windows`` + ``selected_sets_manifest``
- ``expected_output`` from ``apply_output_conflict_policy`` exercised
  against the fixture's natural default filename, and the app's own default name
- ``expected_time`` (cases with a ``time_zone``) from the start of each clip set
- ``expected_events`` (cases with ``event_files``) from ``scan_events``; with a
  ``time_zone`` also the instant at which the app opens each event

A block that the case no longer asks for is removed. No media is read: a stand-in
probe answers with the length each file declares.

Authoring a new fixture: drop a JSON file under
``fixtures/domain/cases/`` containing at minimum::

    {
      "name": "...",
      "description": "...",
      "schema_version": 1,
      "files": [{"path": "..."}, ...]
    }

A file can add ``duration`` (seconds, 60 by default), ``"readable": false``,
``mtime`` and ``size`` (bytes). A case can add ``time_zone`` (an IANA name) and ``event_files``
(``[{"path": ".../event.json", "content": {...}}]``). Then run::

    PYTHONPATH=. python3 script/regen_fixtures.py --write
"""
from __future__ import annotations

import argparse
import difflib
import json
import os
from datetime import datetime, timedelta
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Any, Dict, List, Optional
from zoneinfo import ZoneInfo

from tescam_cli.cli import (
    apply_output_conflict_policy,
    dataset_range,
    default_output_filename,
    probe_copy_lengths,
    recorded_stretch,
)
from tescam_cli.composer import clip_set_duration, select_in_windows
from tescam_cli.domain_contract import (
    datetime_for_manifest,
    layout_manifest,
    scan_manifest,
    selected_sets_manifest,
)
from tescam_cli.events import CamEvent, scan_events
from tescam_cli.ffmpeg_tools import MAX_CLIP_SECONDS
from tescam_cli.layouts import build_camera_layout_plan
from tescam_cli.models import DuplicatePolicy, OutputConflictPolicy, ScanResult
from tescam_cli.scanner import format_clip_timestamp, scan_source

REPO_ROOT = Path(__file__).resolve().parent.parent
FIXTURE_DIR = REPO_ROOT / "fixtures" / "domain" / "cases"

STUB_FFPROBE = Path("/usr/bin/ffprobe")
STUB_DURATION_SECONDS = 60.0
ERROR_MESSAGE_FRAGMENT = "Output file already exists"


class CaseMediaProbe:
    """Answers with what the case declares about each file; nothing is read."""

    def __init__(self, case: Dict[str, Any], source: Path) -> None:
        self.entries = {(source / entry["path"]).resolve(): entry for entry in case["files"]}

    def _entry(self, media_path: Path) -> Dict[str, Any]:
        return self.entries[media_path.resolve()]

    def duration(self, ffprobe: Path, media_path: Path) -> Optional[float]:  # noqa: ARG002
        if not self.has_video_stream(ffprobe, media_path):
            return None
        declared = self._entry(media_path).get("duration", STUB_DURATION_SECONDS)
        return declared if declared <= MAX_CLIP_SECONDS else None  # as the real probe does

    def has_video_stream(self, ffprobe: Path, media_path: Path) -> bool:  # noqa: ARG002
        return self._entry(media_path).get("readable", True)


def materialize_case(case: Dict[str, Any], source: Path) -> None:
    """Write the fixture's declared file tree under ``source``."""
    for entry in case["files"]:
        path = source / entry["path"]
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"x" * entry["size"] if "size" in entry else b"fixture")
        if "mtime" in entry:
            os.utime(path, (entry["mtime"], entry["mtime"]))
    for entry in case.get("event_files", []):
        path = source / entry["path"]
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(entry["content"]), encoding="utf-8")


def scan_case(
    case: Dict[str, Any], source: Path, policy: DuplicatePolicy = DuplicatePolicy.MERGE_BY_TIME
) -> ScanResult:
    zone = case.get("time_zone")
    return scan_source(
        source,
        duplicate_policy=policy,
        copy_lengths=probe_copy_lengths(STUB_FFPROBE, CaseMediaProbe(case, source)),
        zone=ZoneInfo(zone) if zone else None,
    )


def _scan_block(case: Dict[str, Any]) -> Dict[str, Any]:
    blocks: Dict[str, Any] = {}
    with TemporaryDirectory() as temp_dir:
        source = Path(temp_dir)
        materialize_case(case, source)
        for policy in DuplicatePolicy:
            manifest = scan_manifest(scan_case(case, source, policy), source)
            manifest.pop("schema_version", None)
            manifest.pop("type", None)
            blocks[policy.value] = manifest
    return blocks


def _layout_block(case: Dict[str, Any]) -> Dict[str, Any]:
    blocks: Dict[str, Any] = {}
    with TemporaryDirectory() as temp_dir:
        source = Path(temp_dir)
        materialize_case(case, source)
        cameras = scan_case(case, source).cameras
        for profile in ("auto", "legacy4", "sixcam"):
            layout = build_camera_layout_plan(
                profile=profile,
                available_cameras=cameras,
                probed_dimensions={},
            )
            blocks[profile] = layout_manifest(layout)
    return blocks


def _selection_block(case: Dict[str, Any]) -> Dict[str, Any]:
    blocks: Dict[str, Any] = {}
    for policy in DuplicatePolicy:
        with TemporaryDirectory() as temp_dir:
            source = Path(temp_dir)
            materialize_case(case, source)
            scan = scan_case(case, source, policy)
            probe = CaseMediaProbe(case, source)
            whole = recorded_stretch(scan.clip_sets, STUB_FFPROBE, media_probe=probe)
            selected = select_in_windows(scan.clip_sets, [whole], STUB_FFPROBE, media_probe=probe)
            blocks[policy.value] = selected_sets_manifest(selected, source)
    return blocks


def _output_block(case: Dict[str, Any]) -> Dict[str, Any]:
    with TemporaryDirectory() as temp_dir:
        source = Path(temp_dir)
        materialize_case(case, source)
        scan = scan_case(case, source)
        start, end = dataset_range(scan.clip_sets, STUB_FFPROBE, media_probe=CaseMediaProbe(case, source))

    defaults = {
        mode: default_output_filename(mode, start, end)
        for mode in ("lossless", "quality")
    }
    target_name = defaults["lossless"]

    unique_resolution: List[str] = []
    with TemporaryDirectory() as out_dir:
        target = Path(out_dir) / target_name
        for _ in range(3):
            picked = apply_output_conflict_policy(target, OutputConflictPolicy.UNIQUE)
            unique_resolution.append(picked.name)
            picked.touch()

    with TemporaryDirectory() as out_dir:
        target = Path(out_dir) / target_name
        target.touch()
        overwrite_resolved = apply_output_conflict_policy(target, OutputConflictPolicy.OVERWRITE).name

    error_block: Dict[str, Any] = {"raises": False, "exception_type": None, "message_contains": None}
    with TemporaryDirectory() as out_dir:
        target = Path(out_dir) / target_name
        target.touch()
        try:
            apply_output_conflict_policy(target, OutputConflictPolicy.ERROR)
        except RuntimeError as exc:
            assert ERROR_MESSAGE_FRAGMENT in str(exc), (
                f"error policy must surface a message containing {ERROR_MESSAGE_FRAGMENT!r}; "
                f"got: {exc!r}"
            )
            error_block = {
                "raises": True,
                "exception_type": type(exc).__name__,
                "message_contains": ERROR_MESSAGE_FRAGMENT,
            }

    return {
        "app_default_filename": f"tescam_{format_clip_timestamp(start)}_to_{format_clip_timestamp(end)}_evidence_hevc.mp4",
        "default_filename_by_mode": defaults,
        "unique_resolution": unique_resolution,
        "overwrite_with_conflict": overwrite_resolved,
        "error_with_conflict": error_block,
    }


def _time_block(case: Dict[str, Any]) -> Dict[str, Any]:
    with TemporaryDirectory() as temp_dir:
        source = Path(temp_dir)
        materialize_case(case, source)
        clip_sets = scan_case(case, source).clip_sets
    return {"start_utc": [datetime_for_manifest(item.instant) + "Z" for item in clip_sets]}


def _app_trigger(case: Dict[str, Any], source: Path, event: CamEvent) -> Optional[datetime]:
    """The instant at which the app opens ``event``, by the rule in **Events** of the contract.

    The command line has no such choice: it takes a window around both instants of a
    time that came twice. ``None`` without a trigger time, and for an event without
    recordings, which the app does not list.
    """
    # Every copy counts for the pass it was recorded in, so also one that its clip set does not use.
    own = {
        clip_set.instant
        for clip_set in scan_case(case, source, DuplicatePolicy.KEEP_ALL).clip_sets
        if any(path.parent == event.folder for path in clip_set.files.values())
    }
    if event.timestamp is None or not own:
        return None
    clip_sets = scan_case(case, source).clip_sets
    clock = clip_sets[0].clock
    if not clock.is_repeated(event.timestamp):
        return clock.instant(event.timestamp)
    probe = CaseMediaProbe(case, source)
    stretches = [
        (item.instant, item.instant + timedelta(seconds=clip_set_duration(item, STUB_FFPROBE, media_probe=probe)))
        for item in clip_sets if item.instant in own
    ]

    def distance(instant: datetime) -> timedelta:
        return min(max(timedelta(0), start - instant, instant - end) for start, end in stretches)

    first, second = clock.readings(event.timestamp)
    return first if distance(first) < distance(second) else second


def _events_block(case: Dict[str, Any]) -> List[Dict[str, Any]]:
    with TemporaryDirectory() as temp_dir:
        source = Path(temp_dir).resolve()
        materialize_case(case, source)
        block: List[Dict[str, Any]] = []
        for event in scan_events(source):
            block.append({
                "folder": event.folder.relative_to(source).as_posix(),
                "timestamp": datetime_for_manifest(event.timestamp) if event.timestamp else None,
                "reason": event.reason,
            })
            if "time_zone" in case:
                trigger = _app_trigger(case, source, event)
                block[-1]["app_trigger_utc"] = datetime_for_manifest(trigger) + "Z" if trigger else None
        return block


def regenerate(committed: Dict[str, Any]) -> Dict[str, Any]:
    """The case with the blocks that the command line gives now, and no other ``expected_*`` block."""
    case = {key: value for key, value in committed.items() if not key.startswith("expected_")}
    case["expected_scan"] = _scan_block(case)
    case["expected_layout"] = _layout_block(case)
    case["expected_selection"] = _selection_block(case)
    case["expected_output"] = _output_block(case)
    if "time_zone" in case:
        case["expected_time"] = _time_block(case)
    if "event_files" in case:
        case["expected_events"] = _events_block(case)
    return case


def main() -> int:
    parser = argparse.ArgumentParser(description="Compare the domain fixtures with the command line.")
    parser.add_argument("--write", action="store_true", help="store the differences in the fixtures")
    write = parser.parse_args().write
    cases = sorted(FIXTURE_DIR.glob("*.json"))
    if not cases:
        print(f"No fixtures found under {FIXTURE_DIR}")
        return 1
    changed = 0
    for fixture_path in cases:
        committed = fixture_path.read_text(encoding="utf-8")
        rendered = json.dumps(regenerate(json.loads(committed)), indent=2, sort_keys=True) + "\n"
        if rendered == committed:
            continue
        changed += 1
        print("".join(difflib.unified_diff(
            committed.splitlines(keepends=True), rendered.splitlines(keepends=True),
            f"{fixture_path.name} (committed)", f"{fixture_path.name} (command line)",
        )), end="")
        if write:
            fixture_path.write_text(rendered, encoding="utf-8")
    if not changed:
        print("Every fixture matches the command line.")
        return 0
    print(f"{changed} fixture(s) " + ("updated." if write else "differ. Add --write to store the differences."))
    return 0 if write else 1


if __name__ == "__main__":
    raise SystemExit(main())
