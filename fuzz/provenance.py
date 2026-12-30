#!/usr/bin/env python3
"""Says what each binary in $FZ/bin was built from, so that an old one is not taken for the current build.

build.sh writes `<binary>.build.json` next to a binary once that binary is complete: the variant (product or patched), a
digest of the sources, the digest of the binary and the compiler. smoke.sh and differential.py use a binary only when its
record is there and still matches both the binary and the sources of this checkout.

    python3 -I fuzz/provenance.py source TARGET VARIANT                    prints the digest of the sources
    python3 -I fuzz/provenance.py record BINARY VARIANT SOURCE COMPILER    writes the record of a new binary
    python3 -I fuzz/provenance.py check BINARY                             0 when it is current, else 2 and the reason
"""
import hashlib
import json
import os
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VARIANTS = ("product", "patched")


def record_path(binary: Path) -> Path:
    return binary.with_name(binary.name + ".build.json")


def source_digest(target: str, variant: str, root: Path = ROOT) -> str:
    """Everything of this checkout that decides what `target` is. The patches count only where they were applied."""
    files = [root / "fuzz" / "Package.swift", root / "fuzz" / "build.sh",
             root / "Packages" / "TescamTelemetry" / "Package.swift"]
    for folder in (root / "fuzz" / "Sources" / target, root / "Packages" / "TescamTelemetry" / "Sources"):
        files += [p for p in folder.rglob("*") if p.is_file() and not p.name.startswith(".")]
    if variant == "patched":
        files += (root / "fuzz" / "patches").glob("*.patch")
    digest = hashlib.sha256()
    for name, path in sorted((p.relative_to(root).as_posix(), p) for p in files):
        digest.update(f"{name}\0{hashlib.sha256(path.read_bytes()).hexdigest()}\n".encode())
    return digest.hexdigest()


def write_record(binary: Path, variant: str, source: str, compiler: str) -> None:
    """`source` is the digest from before the build: an edit made during the build then shows as a stale binary."""
    record = {"target": binary.name, "variant": variant, "source": source,
              "binary": hashlib.sha256(binary.read_bytes()).hexdigest(), "compiler": compiler}
    descriptor, name = tempfile.mkstemp(dir=binary.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            output.write(json.dumps(record, indent=2) + "\n")
        os.replace(name, record_path(binary))
    finally:
        Path(name).unlink(missing_ok=True)


def check(binary: Path, root: Path = ROOT):
    """(record, None) for a current binary, (None, reason) for any other."""
    if not binary.is_file():
        return None, f"{binary} is missing"
    if not os.access(binary, os.X_OK):
        return None, f"{binary} may not be executed"
    try:
        content = binary.read_bytes()
    except OSError:
        return None, f"{binary} cannot be read"
    try:
        record = json.loads(record_path(binary).read_text(encoding="utf-8"))
        target, variant, source, built = (record[key] for key in ("target", "variant", "source", "binary"))
    except (OSError, ValueError, KeyError, TypeError):
        return None, f"{binary} has no readable record of what it was built from"
    if variant not in VARIANTS or target != binary.name or target not in ("mp4_dump", "mp4_telemetry"):
        return None, f"the record of {binary} belongs to another build"
    if built != hashlib.sha256(content).hexdigest():
        return None, f"{binary} is not the binary that its record describes"
    try:
        current = source_digest(target, variant, root)
    except OSError:
        return None, f"the sources of {binary} cannot be read"
    if source != current:
        return None, f"{binary} was built from other sources than this checkout has"
    return record, None


def main(argv) -> int:
    if len(argv) == 3 and argv[0] == "source" and argv[2] in VARIANTS:
        print(source_digest(argv[1], argv[2]))
    elif len(argv) == 5 and argv[0] == "record" and argv[2] in VARIANTS:
        write_record(Path(argv[1]), *argv[2:])
    elif len(argv) == 2 and argv[0] == "check":
        record, reason = check(Path(argv[1]))
        if reason:
            print(f"{reason}: run fuzz/build.sh", file=sys.stderr)
            return 2
        print(f"{argv[1]}: {record['variant']} build, sources {record['source'][:12]}")
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
