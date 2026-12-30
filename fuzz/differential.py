#!/usr/bin/env python3
"""Replay job (not a fuzzer): every file of a corpus directory through the Swift parser (mp4_dump) and through the
second reading in fuzz/py_reference.py. Disagreements are findings in one of the two. Agreement shows that neither
crashed or miscounted, not that a value is right: both were written with the same understanding of the format. For the
generated seeds the Swift result is also compared with the readings they were built from, which does check values.

    python3 -I fuzz/differential.py CORPUS_DIR [--dump $FZ/bin/mp4_dump] [--out DIR] [--chunk 400] [--keep 50]
                                    [--expected fuzz/expected/mp4_telemetry.json]

Exit status: 0 when every file was compared without a finding, 1 for findings, 2 when no file was compared. Files over
1 MiB are skipped and counted. An mp4_dump that is missing or was not built from the sources of this checkout is refused
with 2, because its results would say nothing about the current parser.

Categories (one line each in OUT/disagreements.tsv):
  wrong-value          Swift does not give the readings that the seed was built from
  swift-crash          mp4_dump died on this file (trap, ASan, hang); the reference result is recorded alongside
  accept-mismatch      one side rejects the file, the other extracts telemetry
  frames-differ        both extract, but frame count or a field differs (first difference named)
Floating point fields are compared by raw bits; two NaN timestamps count as equal.
The first disagreeing files (up to --keep) are copied to OUT/files/ so they can be minimised and replayed.
"""
import argparse
import json
import hashlib
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import provenance  # noqa: E402
import py_reference  # noqa: E402

TIMEOUT_PER_CHUNK = 600
MAX_FILE = 1 << 20


def same_time(a: str, b: str) -> bool:
    fa = struct.unpack(">d", int(a, 16).to_bytes(8, "big"))[0]
    fb = struct.unpack(">d", int(b, 16).to_bytes(8, "big"))[0]
    return a == b or (math.isnan(fa) and math.isnan(fb))


def compare(swift_frames, ref_frames):
    if len(swift_frames) != len(ref_frames):
        return f"frame count swift={len(swift_frames)} reference={len(ref_frames)}"
    for i, (s, r) in enumerate(zip(swift_frames, ref_frames)):
        for key in r:
            sv = s.get(key)
            rv = r[key]
            if key == "t":
                if not same_time(sv, rv):
                    return f"frame {i} t swift={sv} reference={rv}"
            elif sv != rv:
                return f"frame {i} {key} swift={sv} reference={rv}"
    return None


def load_expected(path: Path):
    """SHA-256 of each generated clip: its expected readings. By content, so that a renamed mutation does not match."""
    if not path.is_file():
        return {}
    import seedgen

    stored = json.loads(path.read_text(encoding="utf-8"))
    result = {}
    for name, frames in stored["clips"].items():
        data = seedgen.seeds.get(name, seedgen.regressions.get(name))
        result[hashlib.sha256(data).hexdigest()] = (stored["columns"], frames)
    return result


def compare_expected(swift_frames, columns, rows):
    if swift_frames is None or rows is None:
        return None if swift_frames is None and rows is None else "one side refuses the clip"
    if len(swift_frames) != len(rows):
        return f"frame count swift={len(swift_frames)} expected={len(rows)}"
    for i, (s, row) in enumerate(zip(swift_frames, rows)):
        for key, value in zip(columns, row):
            if key == "t":
                time = struct.unpack(">d", int(s["t"], 16).to_bytes(8, "big"))[0]
                if not math.isclose(time, value, rel_tol=1e-9, abs_tol=1e-6):
                    return f"frame {i} t swift={time} expected={value}"
            elif s.get(key) != value:
                return f"frame {i} {key} swift={s.get(key)} expected={value}"
    return None


def run_chunk(dump: str, files):
    """Returns (results {path: frames|None}, crashed_path|None, detail)."""
    with tempfile.NamedTemporaryFile("w", suffix=".list", delete=False) as handle:
        handle.write("\n".join(str(f) for f in files) + "\n")
        listing = handle.name
    try:
        proc = subprocess.run([dump, "@" + listing], capture_output=True, timeout=TIMEOUT_PER_CHUNK)
        out, rc, detail = proc.stdout, proc.returncode, proc.stderr.decode("utf-8", "replace")[-400:]
    except subprocess.TimeoutExpired as exc:
        out, rc, detail = exc.stdout or b"", -1, "timeout"
    finally:
        os.unlink(listing)
    results = {}
    for line in out.decode("utf-8", "replace").splitlines():
        path, _, rest = line.partition("\t")
        status, _, payload = rest.partition("\t")
        if status == "OK":
            results[path] = json.loads(payload)
        elif status == "ERR":
            results[path] = None
    crashed = None
    if rc != 0:
        for f in files:
            if str(f) not in results:
                crashed = str(f)
                break
    return results, crashed, f"rc={rc} {detail.strip().splitlines()[-1] if detail.strip() else ''}"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("corpus")
    ap.add_argument("--dump", default=os.environ.get("FZ", str(Path.home() / ".cache" / "tescam-fuzz")) + "/bin/mp4_dump")
    ap.add_argument("--out", default="differential-out")
    ap.add_argument("--chunk", type=int, default=400)
    ap.add_argument("--keep", type=int, default=50)
    ap.add_argument("--expected", type=Path, default=Path(__file__).resolve().parent / "expected" / "mp4_telemetry.json")
    args = ap.parse_args()

    found = sorted(p for p in Path(args.corpus).rglob("*") if p.is_file())
    files = [p for p in found if p.stat().st_size <= MAX_FILE]
    skipped = len(found) - len(files)
    if not files:
        print(f"differential: nothing to compare in {args.corpus} ({skipped} file(s) over {MAX_FILE} bytes skipped)",
              file=sys.stderr)
        return 2
    build, reason = provenance.check(Path(args.dump))
    if build is not None and build["target"] != "mp4_dump":
        reason = "the selected program is not the replay dumper"
    if reason:
        print(f"differential: {reason}: run fuzz/build.sh", file=sys.stderr)
        return 2
    print(f"differential: {args.dump}, {build['variant']} build, sources {build['source'][:12]}", file=sys.stderr)
    expected = load_expected(args.expected)
    out = Path(args.out)
    (out / "files").mkdir(parents=True, exist_ok=True)
    rows = []
    counts = {"files": len(files), "skipped-too-large": skipped, "agree": 0, "swift-crash": 0, "accept-mismatch": 0,
              "frames-differ": 0, "wrong-value": 0, "both-reject": 0, "with-frames": 0, "not-compared": 0}
    kept = 0

    def note(path, category, detail):
        nonlocal kept
        rows.append((str(path), category, detail))
        counts[category] += 1
        if kept < args.keep:
            shutil.copy(path, out / "files" / f"{category}-{Path(path).name}")
            kept += 1

    remaining = list(files)
    while remaining:
        chunk, remaining = remaining[:args.chunk], remaining[args.chunk:]
        results, crashed, detail = run_chunk(args.dump, chunk)
        if crashed is not None:
            # The file after the last printed line killed the dumper; check the reference, then carry on with the rest.
            ref = py_reference.parse(Path(crashed).read_bytes())
            note(crashed, "swift-crash", f"{detail}; reference {'rejects' if ref is None else f'extracts {len(ref)} frames'}")
            idx = chunk.index(Path(crashed)) if Path(crashed) in chunk else len(chunk) - 1
            remaining = chunk[idx + 1:] + remaining
            chunk = chunk[:idx]
        for path in chunk:
            key = str(path)
            if key not in results:
                counts["not-compared"] += 1
                continue
            swift = results[key]
            data = Path(path).read_bytes()
            built_from = expected.get(hashlib.sha256(data).hexdigest())
            if built_from:
                diff = compare_expected(swift, *built_from)
                if diff:
                    note(path, "wrong-value", diff)
            ref = py_reference.parse(data)
            if swift is None and ref is None:
                counts["both-reject"] += 1
            elif (swift is None) != (ref is None):
                note(path, "accept-mismatch", f"swift {'rejects' if swift is None else 'accepts'}, reference {'rejects' if ref is None else 'accepts'}")
            else:
                diff = compare(swift, ref)
                if diff:
                    note(path, "frames-differ", diff)
                else:
                    counts["agree"] += 1
                    counts["with-frames"] += 1 if swift else 0

    with open(out / "disagreements.tsv", "w") as handle:
        for row in rows:
            handle.write("\t".join(row) + "\n")
    (out / "summary.json").write_text(json.dumps(counts, indent=2) + "\n")
    print(json.dumps(counts))
    for row in rows[:20]:
        print("  " + "\t".join(row))
    if counts["not-compared"]:
        print(f"differential: {args.dump} gave no result for {counts['not-compared']} file(s)", file=sys.stderr)
        return 1 if rows else 2
    return 1 if rows else 0


if __name__ == "__main__":
    sys.exit(main())
