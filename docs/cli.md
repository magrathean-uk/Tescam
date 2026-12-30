# Python CLI

The CLI is a portable FFmpeg workflow for macOS, Linux and Windows. It reads dashcam clip
trees, resolves camera names and duplicate clips, and plans a selected time range for
export.

The current Xcode targets use native export and do not include FFmpeg in their resource
build phases. Telemetry engraving is an app feature. The CLI does not inspect SEI telemetry
metadata.

## Requirements

Use Python 3.11 or newer (the package does not install on older releases, which no longer get
security fixes), plus `ffmpeg` and `ffprobe` installed separately (the repository
does not ship them) and on `PATH`, or passed with `--ffmpeg`/`--ffprobe` or the
`TESCAM_FFMPEG`/`TESCAM_FFPROBE` environment variables. The hosted test suite runs on
Linux with Python 3.11, 3.13 and 3.15. On macOS and Windows only the quick tests run, without
rendering a movie. The modes `evidence-hevc` (the default), `quality` and `lossless` stop with
an error when the ffmpeg build has no `libx265`; `review` and `share` use VideoToolbox or
`libx265`. FFmpeg 6.1 is the oldest release that the tests are run with. `--list-events`,
`--version` and `--help` need neither tool.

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

The package declares no runtime Python dependencies. An editable install into an active virtual environment is optional if you want the `tescam-cli` entry point on `PATH`. It needs pip 21.3 or newer, which the first command provides:

```sh
python3 -m pip install --upgrade pip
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

`--profile` accepts `auto`, `legacy4`, or `sixcam`. `--duplicate-policy` accepts `merge-by-time`, `prefer-newest`, or `keep-all`. `--dry-run` prints the resolved plan without rendering. `--dry-run-json PATH` writes the schema version 1 manifest to a fresh file, or to standard output when `PATH` is `-`. The manifest's `fps` is the resolved export rate and the additive `frame_rate` object says how it was chosen: the highest declared source rate between 12 and 60 fps, else 36.027 (see the domain contract). The additive `coverage` object lists the clips that cannot be read and every interval in which a camera is black, and `tools` holds the versions of the CLI and of FFmpeg (`null` when FFmpeg does not say). A camera that is missing or cannot be read renders black. A camera whose clip ends early holds its last picture for 0.25 s. Even if the range starts inside that hold, the picture turns black exactly 0.25 s after the camera ended. The same goes for a hole inside a clip: the cell is black until the pictures go on. The run prints the camera and the interval for every black stretch.

`--version` prints the version of the CLI. Options that contradict each other, such as `--event` with `--start`, are refused, and an option without an effect is named in a note on standard error. An empty `--start` or `--end`, for example from an unset shell variable, is an error. Leave the option out to start at the first recording or end at the last one.

Without a source folder, or with `--interactive`, the CLI asks for the source and the main settings; options given on the command line are the suggested answers. When `--dry-run-json` writes to standard output, the questions and their notes go to standard error, so standard output holds only the manifest. A folder can be dragged into the terminal window. When there is no terminal to ask, the source folder must be given.

Use a separate output directory for exports. With `--output-conflict`, `unique` takes the next available numbered name at publication and `error` leaves an occupied name in place. `overwrite` replaces an unrelated destination after a successful encode. The CLI protects every recording in the scan, including copies left out of the plan. It repeats the scan after interactive questions. Even at publication, `overwrite` leaves existing recording names and videos in `EncryptedClips` alone. Without `-o` the movie goes to the `output` folder inside the source; the folder is created when needed. If it is a symbolic link, or if `overwrite` finds a symbolic link at the default file name, the run stops and asks for `-o`.

The default CLI mode is `evidence-hevc`, which uses x265 CRF 6. The other modes are `lossless`, `quality`, `review`, and `share`. On a Mac, `review` and `share` use the hardware encoder. When it does not start, as on Intel Macs, they use x265 instead; the plan names the encoder and the reason. `-o` takes a file or a folder; a path that ends in a slash is a folder and is created when needed. Another movie ending such as `.mov` is replaced by `.mp4`, and any other name gets `.mp4` added, so `trip.v2` becomes `trip.v2.mp4`. The CLI appends a numeric suffix under the default `unique` conflict policy.

## Work directory and disk space

Every clip set is rendered to a part, and the parts are joined at the end. Each available frame count is checked against the plan. If a part is short, the run stops before publishing and leaves earlier parts for inspection. An incomplete batch cannot be reused. The parts go to a temporary folder unless `--workdir` names another place, so an export needs room for the movie twice. The plan shows the folder and the free space, and warns when a rough estimate says that it will not fit. The render keeps a running total of the sizes of the finished parts and checks free space after each part. It reads their sizes again before stopping for lack of space and before joining. A missing or empty part stops the join. If a replacement render reports another decoding error, the CLI names the part, checks the remaining cameras and renders any new gap in black. A failed replacement stops publication.

Before the first part the run saves and removes a small file at the destination, so a folder that cannot take the movie is found at once. If joining or saving fails after all parts are finished, the work directory is kept. Repeat the same command with `--workdir` and that folder: when the clips and options are unchanged, only the last step runs again.

`Done:` is printed after the movie has been written through to the disk.

## Plan and run output

The plan printed before rendering (and by `--dry-run`) shows the footage that will play against the requested clock range, any clock gaps that the movie skips (the first five are listed, then a count), requested time before the first or after the last recording, canvas and cell sizes (and the size before scaling when the canvas would pass the 8192 pixel limit of hardware encoders), the frame rate and whether it fell back to 36.027, which cameras are included, missing (black cells), unreadable (black cells) or hidden (in the sources but outside the layout profile), where a clip cannot be read, starts late or ends early (the first five intervals, then a count), what the mode preserves, and the versions of the CLI and of FFmpeg. The plan trusts the start and the length that the video track of each clip states; damage inside a clip, and pictures that stop before the stated end, show only while it is rendered. Every mode encodes the composed camera grid into a new MP4. `lossless` is lossless for that grid, not for the original streams; original tracks, audio, SEI telemetry and telemetry overlays are never kept (the original clips themselves are the unaltered copy). `--dry-run-json` prints only the manifest; this text is not added to it.

A folder or file inside the source that cannot be read is left out. The run names it in a warning on standard error (the first ten, then a count), because time shown as having no footage may be recorded there. When a clip exists more than once and one copy cannot be read or was cut off, a complete copy is used, whatever the duplicate policy (`keep-all` keeps them all). Damage that leaves the size and the number of pictures as they were shows only while the clip is rendered. The plan counts the damaged copies, and dated videos left out for an impossible date or an unknown camera. If the source folder itself is missing or cannot be read, every mode, including `--list-events`, stops with exit code 1.

Newer cars can encrypt recordings and then write them to `TeslaCam/EncryptedClips`; nothing on a computer can play them. A `.mp4` or `.mov` file is left out as an encrypted clip when a folder in its path is named `EncryptedClips` (in any case, including the source and the folders above it) and the file does not begin like an MP4 (bytes 4 to 7 are not `ftyp`). Ordinary MP4 files there, such as decrypted clips, are read like any other. The plan and a warning on standard error say how many clips were left out, and the manifest holds the number in `encrypted_clip_count`. A source with no other clips stops with exit code 1. To see the footage, decrypt the clips at dashcam.tesla.com with a Tesla account that was linked to the car when it recorded them, then open the decrypted clips. Switching off Controls > Safety > Encrypt Dashcam Recordings in the car affects future recordings only. An `event.json` in such a folder that cannot be parsed is skipped without a warning. When `--list-events` or `--event` finds no event, it says whether the source holds encrypted clips.

Clip names hold a local time without an offset. The plan reads them in this computer's time zone and measures gaps in real time, so a change to summer time is not a gap. In the hour that comes twice when the clocks go back, the file dates tell the two passes apart where they can; the plan warns that these times can be an hour off, and a time inside that hour in `--start` or `--end` counts in both passes. `--event` takes the footage around the trigger in real time; a trigger inside that hour gives the footage around both moments it can mean. A name inside the hour skipped in spring shows that the camera did not follow the change; all times are then taken as the camera's own clock.

Control characters and text direction controls in event texts, folder names and file names are printed as visible escapes such as `\x1b`. Characters that the output encoding lacks are escaped as well. The JSON manifest is not changed.

`--list-events` and `--event` look for `event.json` in every folder below the source, so the source can be the whole drive, `SentryClips` or a single event folder. Like the clip scan, they skip hidden folders and links. An event file that cannot be read is named in a warning on standard error, and the other events are still listed. `--pre` and `--post` take 0 to 86400 seconds and must add up to more than 0.001 seconds, because the selection leaves out shorter passages.

`--list-events` shortens long reasons and marks them with `…`; add `--full-reasons` to see them in full. `--event N` prints the chosen event in full before the plan.

While a part is rendered, a terminal shows the share that is done, the speed and the time left. In a log file or a pipe the same line appears every 30 seconds. `--loglevel` sets the detail of FFmpeg's log in the report of a failed step; a render that works does not show the log.

A finished run prints `Done:` with the path actually published, and notes when the planned name was taken in the meantime (the existing file is unchanged), when the name asked for had become free, or when `overwrite` replaced a file. Wrong options end with exit code 2 before anything is read. Ending the input at a question (Ctrl-D) cancels with exit code 130. An interrupted run (exit 130) or failed run (exit 1) prints `Status: interrupted` or `Status: failed` on standard error, says whether anything was published, what happened to each destination path (left unchanged, nothing written), and whether the work directory was removed or kept. A work directory the CLI created itself is removed unless `--keep-workdir` is given or all its parts are finished; one named with `--workdir` is always kept. Ending the command with SIGTERM or by closing the terminal counts as an interruption and stops FFmpeg too. A run that was killed can leave a hidden, unfinished movie or a work directory behind; the next render lists them and deletes nothing.
