# Tescam fuzzing

Coverage-guided libFuzzer harness for the MP4 telemetry parser (`Packages/TescamTelemetry`, the code that reads the
SEI telemetry out of a dashcam file the user picked), plus a replay script that compares the Swift parser with an
independent Python reading of the format. Nothing here ships; the app does not depend on `fuzz/`.

| Target | Weight | Kind | What it covers |
|---|---|---|---|
| `mp4_telemetry` | 3 | libFuzzer + ASan | `TelemetryParser.parseTimeline(data:)`: box walker (32-bit, 64-bit and run-to-end sizes), `moov/trak/mdia/minf/stbl/stsd/avc1/avcC`, `mdhd`, `stts`, length-prefixed NAL units, SEI extraction, emulation-prevention stripping, the protobuf decoder, `TelemetryTimeline.closest(to:)` |
| `mp4_python_differential` | 1 | replay job (`differential.py`), not a fuzzer | every file of a corpus through Swift (`mp4_dump`) and `py_reference.py`; disagreements are findings |

`tescam.py` and `tescam_cli` have no MP4 or SEI parser (the CLI says so: `sei_inspection: not_performed`), so
`py_reference.py` is an independent Python implementation of the format, not product code. It was written from the format,
not translated line by line, but by the same author, so a shared misreading of the format would not show up.

## Oracles beyond crashes (`Sources/mp4_telemetry/Harness.swift`)
- no trap, no hang (libFuzzer `-timeout=10`), no ASan finding;
- parsing is deterministic (two parses agree, errors included; floats compared as raw bits so NaN equals NaN);
- box sizes and counts are never trusted beyond the buffer: `frames * 5 <= input size` (each frame needs a length-prefixed NAL);
- `closest(to:)` always returns a member of the timeline and, on sorted finite timestamps, the nearest frame (linear scan);
- `TESCAM_FUZZ_STRICT=1` adds "timestamps are finite and non-decreasing". Off by default because a zero `mdhd` timescale gives
  non-finite timestamps today (finding 2 below).

Caps: input at most 1 MiB (campaign `max_len` 65536). The parser caps its duration table at 1,000,000 samples; a hostile
`stts` makes that the slowest path (about 10-20 ms), so an input stays far below 1 s. No file or network access.

## Layout
- `Package.swift`, `Sources/mp4_telemetry/Harness.swift`, `Sources/mp4_dump/main.swift`: fuzz-only SwiftPM package; the product
  package is the unchanged `../Packages/TescamTelemetry`.
- `seedgen.py`: writes `seeds/mp4_telemetry/` (66 synthetic MP4s, each under 4 KB except one of 35 KB: plain clips, untimed clips, every SEI field
  and edge value, malformed structure) and `regressions/mp4_telemetry/` (inputs that crash the product today). Deterministic; no
  real dashcam footage or real telemetry (fictional coordinates).
- `dicts/mp4_telemetry.dict`, `campaign.tsv` (`target workers max_len timeout_s rss_mb`; workers are the plan weights, 3 for
  `mp4_telemetry`), `hostman-build.sh`, `smoke.sh`, `install-toolchain.sh`, `Containerfile` and `apptainer.def`.
- `patches/known-bugs.patch`: candidate product fixes for the crashes below.

## Build and run
```
# hostman (x86_64, project name fuzz-tescam; the toolchain in /work/fuzz-swift-toolchain is reused, installed only if absent)
~/dev/records/hostman/bin/hostman-run fuzz-tescam --src <worktree root> -- bash fuzz/hostman-build.sh
~/dev/records/hostman/bin/hostman-run fuzz-tescam --src <worktree root> -- bash fuzz/smoke.sh      # 60 s, taskset -c 0-1

# AIRR (aarch64): inside the image from fuzz/Containerfile (swift:6.4.3-noble, multi-arch; apptainer.def is the twin)
apptainer exec --bind "$SRC:/src" --bind "$FZ:/fz" tescam-fuzz.sif env FZ=/fz HOSTMAN_JOBS=16 bash /src/fuzz/hostman-build.sh
```
The build needs no network: the only dependency is the local product package. `hostman-build.sh` builds the fuzz variant
against a patched copy of the product package (`FUZZ_APPLY_KNOWN_FIXES=1`, the default) so the campaign does not re-find
the known crashes; `FUZZ_APPLY_KNOWN_FIXES=0` builds the product exactly as it is. `$FZ/bin/VARIANT` says which.

Reproduce a crash: `$FZ/bin/mp4_telemetry <file>` (add `-runs=1`). Minimise: `-minimize_crash=1 -exact_artifact_path=min.bin <file>`.
Replay a corpus: `python3 -I fuzz/differential.py <corpus dir> --dump $FZ/bin/mp4_dump --out <report dir>`; a file that
makes `mp4_dump` trap is reported as `swift-crash` and the replay carries on with the next one.

## Known findings
See the next section for the current list. Reproducers are in `regressions/mp4_telemetry/` and become unit tests when the
product is fixed; `patches/known-bugs.patch` is a candidate fix (apply with `git apply` from the repo root).
