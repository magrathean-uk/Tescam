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

## Known findings (8 December 2026, product code not changed)
Reproducers are in `regressions/mp4_telemetry/` and become unit tests when the product is fixed;
`patches/known-bugs.patch` is the candidate fix (`git apply` from the repo root; the fuzz build applies it to a copy).

1. **Arithmetic traps on crafted files (crash when a clip is opened or indexed; local file, no memory corruption).**
   - `ProtoSeiDecoder.decode`: `Int(v)` on the gear (field 2) and autopilot (field 10) varints traps for values of 2^63 or more
     (`sei-gear-varint-2pow63`, `sei-autopilot-varint-max`; found by the fuzzer in smoke 1, 21 s in).
   - `ProtoReader.skipField`, wire type 2: `Int(len)` traps for lengths of 2^63 or more, and `offset + l` overflows for lengths
     near `Int.max` (`sei-skip-bytes-len-2pow63`, `sei-skip-bytes-len-intmax`).
   - `SafeBinaryReader.readMP4BoxHeader`: `boxStart + Int(boxSize)` overflows for a 64-bit box size close to 2^63, at top level
     or inside `moov` (`bad-box-size-64bit-overflow`, `bad-nested-size-overflow`). The existing guards check the size against
     `Int.max` but not against the room left in the parent.
   Fix: `Int(exactly:)` for the varints, compare lengths against `data.count - offset`, check the box size against
   `parentEnd - boxStart` before adding. All six inputs trap the unpatched parser and pass the patched one.
2. **Zero media timescale gives non-finite timestamps (low).** `mdhd` timescale 0 makes every sample duration infinite or NaN, so
   `TelemetryFrame.timestampMs` is inf/NaN and `closest(to:)` stops being meaningful (`seeds/mp4_telemetry/bad-timescale-zero`).
   Caught by `TESCAM_FUZZ_STRICT=1`. Not in the patch (a behaviour choice: treating timescale 0 as "no usable config" would fall
   back to the untimed path).
3. **Duplicate parser.** `tools/TescamOverlayGenerator.swift` carries an older copy of the same parser with the same `Int(v)` (gear,
   autopilot) and `Int(len)` traps (its box walker is different, not reviewed). It is not fuzzed and not covered by the patch.
4. Not a bug: a hostile `stts` makes the parser build its 1,000,000-sample duration table (the existing cap), which is why
   exec/s is a few hundred rather than thousands.

## Known-crash guard (`FUZZ_STRICT`)
The `ProtoSeiDecoder` / `skipField` / `readMP4BoxHeader` arithmetic traps (see Known findings) are guarded at build time: by
default `hostman-build.sh` builds a patched copy of the product package (`patches/known-bugs.patch`), so the campaign does not
re-find them. `FUZZ_STRICT=1` (or `FUZZ_APPLY_KNOWN_FIXES=0`) at build time builds the unpatched product and, at run time,
also switches on the strict timestamp oracle (zero mdhd timescale; `TESCAM_FUZZ_STRICT=1` still works). Repros:
`regressions/mp4_telemetry/` (six files, trap unpatched). Listed in `/Users/bolyki/dev/records/fuzzing/KNOWN-CRASHES.md`.
