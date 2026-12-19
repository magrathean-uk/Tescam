# Python CLI

The CLI is a portable FFmpeg workflow for macOS, Linux and Windows. It reads dashcam clip
trees, resolves camera names and duplicate clips, and plans a selected time range for
export.

The current Xcode targets use native export and do not include FFmpeg in their resource
build phases. Native Original passthrough and telemetry engraving are app features. The CLI
does not inspect SEI telemetry metadata and does not apply native camera-track cuts.

## Requirements

Use Python 3.9 or newer, plus `ffmpeg` and `ffprobe` installed separately (the repository
does not ship them) and on `PATH`, or passed with `--ffmpeg`/`--ffprobe` or the
`TESCAM_FFMPEG`/`TESCAM_FFPROBE` environment variables. The CLI test suite and package build
are verified with Python 3.14.7. Evidence and lossless HEVC modes require an ffmpeg build
with `libx265`.

## Quick start

Run the CLI from the repository root:

```sh
./tescam-cli
```

The compatibility adapters invoke the same Python module:

```sh
python3 tescam.py
./tescam.sh
```

The package declares no runtime Python dependencies. An editable install into an active virtual environment is optional if you want the `tescam-cli` entry point on `PATH`:

```sh
python3 -m pip install -e .
tescam-cli /path/to/Tescam --dry-run-json -
```

Useful non-interactive examples:

```sh
tescam-cli /path/to/Tescam --start 2026-01-01_12-00-00 --end 2026-01-01_12-05-00 -o export.mp4
tescam-cli /path/to/Tescam --profile sixcam --mode review -o review.mp4
tescam-cli /path/to/Tescam --list-events
tescam-cli /path/to/Tescam --event 1 --pre 30 --post 30 -o event.mp4
```

## Options

`--profile` accepts `auto`, `legacy4`, or `sixcam`. `--duplicate-policy` accepts `merge-by-time`, `prefer-newest`, or `keep-all`. `--dry-run` prints the resolved plan without rendering. `--dry-run-json PATH` writes the schema version 1 manifest to a fresh file, or to standard output when `PATH` is `-`. The manifest's `fps` is the resolved export rate and the additive `frame_rate` object says how it was chosen: the highest declared source rate between 12 and 60 fps, else 36.027 (see the domain contract). A camera whose clip ends early, is missing or cannot be read renders black from that point, and the run prints the camera and the interval.

Use a separate output directory for exports. With `--output-conflict`, `unique` takes the next available numbered name at publication and `error` leaves an occupied name in place. `overwrite` replaces an unrelated destination after a successful encode. The CLI refuses destinations that point to source recordings.

The default CLI mode is `evidence-hevc`, which uses x265 CRF 6 when the selected ffmpeg encoder supports it. The other modes are `lossless`, `quality`, `review`, and `share`. The CLI normalizes a non-`.mp4` output path to `.mp4` and appends a numeric suffix under the default `unique` conflict policy.
