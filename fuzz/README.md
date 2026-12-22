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
- `TESCAM_FUZZ_STRICT=1` adds "timestamps are finite and non-decreasing". Off by default; finding 2 below, the reason
  for that, is fixed.

Caps: input at most 1 MiB (campaign `max_len` 65536). The parser caps its duration table at 1,000,000 samples; a hostile
`stts` makes that the slowest path (about 10-20 ms), so an input stays far below 1 s. No file or network access.

## Layout
- `Package.swift`, `Sources/mp4_telemetry/Harness.swift`, `Sources/mp4_dump/main.swift`: fuzz-only SwiftPM package; the product
  package is the unchanged `../Packages/TescamTelemetry`.
- `seedgen.py`: writes `seeds/mp4_telemetry/` (66 synthetic MP4s, each under 4 KB except one of 35 KB: plain clips, untimed clips, every SEI field
  and edge value, malformed structure) and `regressions/mp4_telemetry/` (inputs that crashed the product before the fix). Deterministic; no
  real dashcam footage or real telemetry (fictional coordinates).
- `dicts/mp4_telemetry.dict`, `campaign.tsv` (`target workers max_len timeout_s rss_mb`; workers are the plan weights, 3 for
  `mp4_telemetry`), `hostman-build.sh`, `smoke.sh`, `install-toolchain.sh`, `Containerfile` and `apptainer.def`.
- `patches/`: product fixes that are not merged yet; none at present.

## Build and run
On Linux with Swift 6.2 or later, or inside the image from `fuzz/Containerfile` (`apptainer.def` is its twin), from the
root of the repository:
```
export FZ=<output folder>          # build products, logs and crash files
bash fuzz/hostman-build.sh
bash fuzz/smoke.sh                 # 60 s, taskset -c 0-1
```
If no Swift 6 compiler is found, the build script installs one under `FUZZ_SWIFT_ROOT`, which needs the network. The build
itself needs none: the only dependency is the local product package. While `patches/` holds no patch file, the script
builds the product source as it is and `$FZ/bin/VARIANT` says `product`; see `patches/README.md` for the other case.

Reproduce a crash: `$FZ/bin/mp4_telemetry <file>` (add `-runs=1`). Minimise: `-minimize_crash=1 -exact_artifact_path=min.bin <file>`.
Replay a corpus: `python3 -I fuzz/differential.py <corpus dir> --dump $FZ/bin/mp4_dump --out <report dir>`; a file that
makes `mp4_dump` trap is reported as `swift-crash` and the replay carries on with the next one.

## Known findings
Findings 1 and 2 are fixed in the product and covered by the package tests
(`swift test --package-path Packages/TescamTelemetry`). The six files in `regressions/mp4_telemetry/` are read by those tests.

1. **Fixed: arithmetic traps on crafted files.** A gear, driver-assistance or field-length value of 2^63 or more, a field
   length near `Int.max` and a 64-bit box size close to 2^63 each stopped the process. The parser now converts with
   `Int(exactly:)` and compares every length with the room that is left before it adds.
2. **Fixed: zero media time scale.** `mdhd` time scale 0 gave times that were infinite or not a number. Such a clip now counts
   as one without a timing table and takes estimated times (`seeds/mp4_telemetry/bad-timescale-zero`).
3. **Open: duplicate parser.** `tools/TescamOverlayGenerator.swift` carries an older copy of the same parser with the same
   `Int(v)` (gear, driver assistance) and `Int(len)` traps (its box walker is different, not reviewed). It is not fuzzed.
4. **Open: the Python reference follows the old rules.** `py_reference.py` still divides by a zero time scale, reads every unit
   type in a clip without an index and has no 64 KB limit for a telemetry unit. `differential.py` reports such files as
   `frames-differ`, among them the seed `bad-timescale-zero`, until the reference is changed too.
5. Not a bug: a hostile `stts` makes the parser build its 1,000,000-sample duration table (the existing cap), which is why
   exec/s is a few hundred rather than thousands.
