# Tescam fuzzing

Coverage-guided libFuzzer harness for the MP4 telemetry parser (`Packages/TescamTelemetry`, the code that reads the
SEI telemetry out of a dashcam file the user picked), plus a replay script that compares the Swift parser with a second
reading in Python and with the values the generated clips were built from. Nothing here ships; the app does not depend
on `fuzz/`.

| Target | Weight | Kind | What it covers |
|---|---|---|---|
| `mp4_telemetry` | 3 | libFuzzer + ASan | `TelemetryParser.parseTimeline(data:)`: box walker (32-bit, 64-bit and run-to-end sizes), `moov/trak/mdia/minf/stbl/stsd/{avc1/avcC, hvc1 or hev1/hvcC}`, `mdhd`, `stts`, length-prefixed H.264 and H.265 NAL units, SEI extraction, emulation-prevention stripping, the protobuf decoder, `TelemetryTimeline.closest(to:)` |
| `mp4_python_differential` | 1 | replay job (`differential.py`), not a fuzzer | every file of a corpus through Swift (`mp4_dump`) and `py_reference.py`; disagreements are findings. A crash and arithmetic check, except for the generated clips, whose values are checked too |

`tescam.py` and `tescam_cli` have no MP4 or SEI parser (the CLI says so: `sei_inspection: not_performed`), so
`py_reference.py` is a second implementation of the format, not product code. It has the same author and makes the same
choices as the Swift parser where the format leaves one, so "agree" means that neither crashed or miscounted. It does not
mean that a value is right.

Right values come from another place: `seedgen.py` knows what it puts into each clip and writes that to
`expected/mp4_telemetry.json`. The package tests compare the Swift parser with it, including which clips are incomplete. The replay script
`differential.py` reports a generated clip with another result as `wrong-value`. Three things
stay unchecked, because no real recording is in this repository: that the generated clips look like the ones a car
writes, that the type and length of the SEI payload are right (both parsers find the message by the marker bytes alone), and that
the pictures are counted rightly. A picture starts at the first slice, identified in H.264 by macroblock zero.
This supports a frame per picture, even when the frame encodes interlaced material. Two separately coded fields in one
sample can each start at macroblock zero. Timing for that layout is unsupported. The reference uses the sample tables
where a clip has them.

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
- `seedgen.py`: writes `seeds/mp4_telemetry/` (79 synthetic MP4s, each under 4 KB except one of 35 KB: plain clips, untimed clips, an H.264 clip with several slices per picture, H.265 clips, every SEI field
  and edge value, malformed structure), `regressions/mp4_telemetry/` (inputs that crashed the product before the fix) and
  `expected/mp4_telemetry.json`. Deterministic; no real dashcam footage or real telemetry (fictional coordinates). It replaces
  its own files and refuses a folder that holds anything else, so it cannot delete a corpus; `--seeds`, `--regressions` and
  `--expected` write to other places.
- `dicts/mp4_telemetry.dict`, `campaign.tsv` (`target workers max_len timeout_s rss_mb`; workers are the plan weights, 3 for
  `mp4_telemetry`), `build.sh`, `provenance.py`, `smoke.sh`, `install-toolchain.sh`, `Containerfile` and `apptainer.def`.
- `patches/`: product fixes that are not merged yet; none at present.

## Build and run
On Linux with Python 3 and Swift 6.4 or later, or inside the image from `fuzz/Containerfile` (`apptainer.def` is its
twin), from the root of the repository:
```
export FZ=<output folder>          # build products, logs and crash files
bash fuzz/build.sh
bash fuzz/smoke.sh                 # 60 s, taskset -c 0-1
```
If no such compiler is found, the build script installs one under `FUZZ_SWIFT_ROOT`, which needs the network. The build
itself needs none: the only dependency is the local product package. While `patches/` holds no patch file, the script
builds the product source as it is; see `patches/README.md` for the other case.

`FUZZ_TARGETS="mp4_telemetry"` (or `mp4_dump`) builds only that binary and leaves the other one alone. Next to each binary,
`$FZ/bin/<target>.build.json` says what it was built from: the variant (`product` or `patched`), digests of the sources and
of the binary, and the compiler. The smoke run and the replay end with 2 when a binary is missing, has no record or no longer
matches the sources of the checkout; build it again then. A target that fails to build leaves no binary behind.
A later target that was never attempted keeps its binary and record. Concurrent builds need different `FZ` folders
because they would otherwise share SwiftPM scratch directories and output binaries.

The smoke run ends with 0 only when every target ran and found nothing, with 1 for a crash or an empty run and with 2
when it could not start. Each run keeps its crash files in a new folder, `$FZ/crashes/<target>/<time>-<process>`.

Reproduce a crash: `$FZ/bin/mp4_telemetry <file>` (add `-runs=1`). Minimise: `-minimize_crash=1 -exact_artifact_path=min.bin <file>`.
Replay a corpus: `python3 -I fuzz/differential.py <corpus dir> --dump $FZ/bin/mp4_dump --out <report dir>`; a file that
makes `mp4_dump` trap is reported as `swift-crash` and the replay carries on with the next one. It ends with 2 when it
compared nothing. Files over 1 MiB, such as real one-minute clips, are skipped and counted in the summary.

## Known findings
Findings 1 and 2 are fixed in the product and covered by the package tests
(`swift test --package-path Packages/TescamTelemetry`). The six files in `regressions/mp4_telemetry/` are read by those tests.

1. **Fixed: arithmetic traps on crafted files.** A gear, driver-assistance or field-length value of 2^63 or more, a field
   length near `Int.max` and a 64-bit box size close to 2^63 each stopped the process. The parser now converts with
   `Int(exactly:)` and compares every length with the room that is left before it adds.
2. **Fixed: zero media time scale.** `mdhd` time scale 0 gave times that were infinite or not a number. Such a clip now counts
   as one without a timing table and takes estimated times (`seeds/mp4_telemetry/bad-timescale-zero`).
3. **Fixed: duplicate parser.** An unused overlay generator carried an older copy of the same parser with the same traps. It
   has been removed.
4. **Fixed: the Python reference followed old rules.** It now has the same rules for a zero time scale, for clips without an
   index and for the 64 KB limit of a telemetry unit, so a disagreement is worth reading again.
5. Not a bug: a hostile `stts` makes the parser build its 1,000,000-sample duration table (the existing cap), which is why
   exec/s is a few hundred rather than thousands.
