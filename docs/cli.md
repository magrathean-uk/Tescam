# Python CLI

The CLI is a portable FFmpeg workflow for macOS, Linux and Windows. It reads dashcam clip
trees, resolves camera names and duplicate clips, and plans a selected time range for
export.

The current Xcode targets use native export and do not include FFmpeg in their resource
build phases. Telemetry engraving is an app feature. The CLI does not inspect SEI telemetry
metadata and does not apply native camera-track cuts.

## Requirements

Use Python 3.9 or newer, plus `ffmpeg` and `ffprobe` installed separately (the repository
does not ship them) and on `PATH`, or passed with `--ffmpeg`/`--ffprobe` or the
`TESCAM_FFMPEG`/`TESCAM_FFPROBE` environment variables. The CLI test suite and package build
are verified with Python 3.14.7. Evidence and lossless HEVC modes require an ffmpeg build
with `libx265`. FFmpeg 6.1 is the oldest release that the tests are run with.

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

`--profile` accepts `auto`, `legacy4`, or `sixcam`. `--duplicate-policy` accepts `merge-by-time`, `prefer-newest`, or `keep-all`. `--dry-run` prints the resolved plan without rendering. `--dry-run-json PATH` writes the schema version 1 manifest to a fresh file, or to standard output when `PATH` is `-`. The manifest's `fps` is the resolved export rate and the additive `frame_rate` object says how it was chosen: the highest declared source rate between 12 and 60 fps, else 36.027 (see the domain contract). A camera whose clip ends early, is missing or cannot be read renders black from that point, and the run prints the camera and the interval for every such stretch. The same goes for a hole inside a clip: the cell is black until the pictures go on.

Use a separate output directory for exports. With `--output-conflict`, `unique` takes the next available numbered name at publication and `error` leaves an occupied name in place. `overwrite` replaces an unrelated destination after a successful encode. The CLI refuses destinations that point to source recordings. Without `-o` the movie goes to the `output` folder inside the source; if that folder is a symbolic link, the run stops and asks for `-o`.

The default CLI mode is `evidence-hevc`, which uses x265 CRF 6 when the selected ffmpeg encoder supports it. The other modes are `lossless`, `quality`, `review`, and `share`. On a Mac, `review` and `share` use the hardware encoder. When it does not start, as on Intel Macs, or when the movie is larger than 8192 pixels on a side, they use x265 instead; the plan names the encoder and the reason. The CLI normalizes a non-`.mp4` output path to `.mp4` and appends a numeric suffix under the default `unique` conflict policy.

## Work directory and disk space

Every clip set is rendered to a part, and the parts are joined at the end. The parts go to a temporary folder unless `--workdir` names another place, so an export needs room for the movie twice. The plan shows the folder and the free space, and warns when a rough estimate says that it will not fit. During the render the size of the finished parts is used instead, and the run stops early when the rest cannot fit.

Before the first part the run saves and removes a small file at the destination, so a folder that cannot take the movie is found at once. If joining or saving fails after all parts are finished, the work directory is kept. Repeat the same command with `--workdir` and that folder: when the clips and options are unchanged, only the last step runs again.

`Done:` is printed after the movie has been written through to the disk.

## Plan and run output

The plan printed before rendering (and by `--dry-run`) shows the footage that will play against the requested clock range, any clock gaps that the movie skips (the first five are listed, then a count), requested time before the first or after the last recording, canvas and cell sizes, the frame rate and whether it fell back to 36.027, which cameras are included, missing (black cells) or hidden (in the sources but outside the layout profile), and what the mode preserves. Every mode encodes the composed camera grid into a new MP4. `lossless` is lossless for that grid, not for the original streams; original tracks, audio, SEI telemetry and telemetry overlays are never kept (the original clips themselves are the unaltered copy). `--dry-run-json` prints only the manifest; this text is not added to it.

A folder inside the source that cannot be read is left out. The run names it in a warning on standard error (the first ten, then a count), because time shown as having no footage may be recorded there. If the source folder itself is missing or cannot be read, every mode, including `--list-events`, stops with exit code 1.

Control characters and text direction controls in event texts, folder names and file names are printed as visible escapes such as `\x1b`. Characters that the output encoding lacks are escaped as well. The JSON manifest is not changed.

`--list-events` shortens long reasons and marks them with `…`; add `--full-reasons` to see them in full. `--event N` prints the chosen event in full before the plan.

While a part is rendered, a terminal shows the share that is done, the speed and the time left. In a log file or a pipe the same line appears every 30 seconds. `--loglevel` sets the detail of FFmpeg's log in the report of a failed step; a render that works does not show the log.

A finished run prints `Done:` with the path actually published, and notes when the planned name was taken (the existing file is unchanged) or when `overwrite` replaced a file. An interrupted run (exit 130) or failed run (exit 1) prints `Status: interrupted` or `Status: failed` on standard error, says whether anything was published, what happened to each destination path (left unchanged, nothing written), and whether the work directory was removed or kept. A work directory the CLI created itself is removed unless `--keep-workdir` is given or all its parts are finished; one named with `--workdir` is always kept. Ending the command with SIGTERM or by closing the terminal counts as an interruption and stops FFmpeg too. A run that was killed can leave a hidden, unfinished movie or a work directory behind; the next render lists them and deletes nothing.
