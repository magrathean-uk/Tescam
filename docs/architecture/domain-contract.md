# Tescam Domain Contract

This contract pins the behavior that must stay aligned between the native app (macOS, iPhone and iPad) and the Python CLI. The app remains the shipping export path on those platforms. The CLI remains portable and dependency-light.

## Camera vocabulary

The canonical camera values, in canonical render order, are:

```text
front, back, left_repeater, right_repeater, left, right, left_pillar, right_pillar
```

Camera tokens parsed from filenames are lowercased, hyphens converted to underscores, repeated underscores collapsed, and trailing numeric suffixes removed. After normalization, accepted aliases are: `fwd` / `forward` → `front`; `rear` / `rear_camera` → `back`; `left_rear` → `left_repeater`; `right_rear` → `right_repeater`. Tokens containing both a side word and `pillar` map to the pillar camera on that side; tokens containing both a side word and `repeat` map to the repeater on that side. Tokens that do not normalize to one of the canonical values are ignored.

## Clip file discovery

Source inputs are treated as untrusted media trees. Recursive scans consider regular `.mp4` and `.mov` files whose basename matches:

```text
YYYY-MM-DD_HH-MM-SS-CAMERA.(mp4|mov)
```

The timestamp is parsed with `yyyy-MM-dd_HH-mm-ss` / `%Y-%m-%d_%H-%M-%S`; **Recording time** below says which instant it means. The `CAMERA` token is normalized using the rules in **Camera vocabulary** above. Files with unsupported extensions, hidden path components or other names are ignored. Hidden path components are any relative path segment beginning with `.`. A video whose name has the form above but an impossible date or an unknown camera is left out and counted (`rejected_name_count`).

A folder or file that cannot be read does not stop the scan. It is reported with the reason (in the app's coverage list and log, on the command line's standard error) and counted (`unreadable_item_count`). As long as there is one, the app does not call missing time "not recorded", because it may be recorded there. A source without any recording then does not open, and the message says that something could not be read (the app names two folders and two files and counts the others) instead of only that there are no recordings.

A file is listed once, also when one chosen source lies inside another.

Newer cars can encrypt recordings and then write them to `TeslaCam/EncryptedClips`, where no computer can play them. An encrypted clip is a regular `.mp4` or `.mov` file with any name, below a folder called `EncryptedClips` (in any letter case, also when that is the chosen source or a folder above it), whose bytes 4 to 7 are not `ftyp`. Every ordinary MP4 has `ftyp` there, so clips that somebody decrypted into such a folder follow the normal rules, and so does a file that cannot be opened. Files outside such folders are never opened for this. Encrypted clips are left out before their names are judged and counted (`encrypted_clip_count`); they are neither clip sets nor duplicates. A source with nothing else does not open, and the message says why and names the two ways out: decrypting at dashcam.tesla.com, or switching encryption off in the car for future recordings. A mixed source opens with its readable clips and says how many were left out. As long as there is one, missing time is not called "not recorded" either. Nothing is decrypted here.

Paths are compared byte by byte in UTF-8, in the spelling the file system returns, with `/` between the parts on every platform. Wherever this contract says "earliest path", it means this order.

## Recording time

A clip name holds a wall-clock time without an offset. It is read in the time zone of the process that scans, or in the zone the caller names. Order, lengths, gaps and overlaps are measured between instants, never between wall-clock times: at the change to summer time a clip at 01:59 and the next at 03:00 follow each other without a gap.

- **A time that was skipped** when the clocks went forward is kept. Such a name shows that the camera did not follow the zone. Every name in the scan is then read with one fixed offset, the one in force just before the earliest skipped time found, so all times are shown exactly as in the names. The clip sets with such a name are counted (`skipped_time_count`) and the app and the command line say so.
- **A time that came twice** when the clocks went back can mean two instants. A file last changed between the first instant and the second was written in the first pass, and one changed within the same length of time after the second instant in the second pass. A file whose date proves neither, for example after a copy, joins the pass that the other files with its timestamp prove; if they prove none or both, it counts as the second. The first pass is placed before the second, and the same timestamp in both passes makes two clip sets, not a duplicate. File dates can be wrong, so every clip set from such an hour is counted (`repeated_time_count`) and shown with the warning that its time can be an hour off.

Command line only, because the app selects on its timeline: a range covers all footage recorded while the clock showed those times, and nothing else. Where one of its times lies in a repeated hour, the range is cut at the clock change into two stretches, the first pass before the second. A time in a skipped hour counts as the clock change itself. Without `--start` or `--end` the range runs from the first recording or to the last one in real time. A window around an event (`--event`) is measured in real time from the trigger; a trigger in a repeated hour gives one window for each of its two instants. The app opens such an event at the one instant nearest to the event's own recordings (see **Events**), so with footage from one pass both show the same moments.

## Duplicate policy

A duplicate file is a file with the same timestamp and normalized camera as another indexed file.

The app always merges by time. The command line offers all three policies.

`merge-by-time` produces one clip set per timestamp. Of the copies of a timestamp-camera pair it keeps a readable one before one that cannot be read, then the longest, then the larger file, then the earliest path. Copies within 0.25 s of the longest count as equally long. The larger file comes into it because a copy that was cut off can still declare its full length. A size that cannot be read counts as 0.

`prefer-newest` produces one clip set per timestamp. It also keeps a readable copy before one that cannot be read, then the one with the greatest modification time, then the earliest path.

A copy is readable when it has a video track and a length of at most 10 minutes; a longer one is not believed (**Clip grouping and sort order**). The app reads every clip during the scan; the command line asks FFprobe only about clips that exist more than once. The command line goes one step further: when copies differ in size, it also counts the pictures, and a copy that holds fewer than it declares counts as unreadable as long as another copy is complete. The files left out because another copy can be read are counted (`damaged_copy_count`).

`keep-all` keeps the first timestamp set as the primary set. If a later file has a camera that is missing from the primary set, it is added to the primary set. If a later file duplicates an existing timestamp-camera pair, it creates an additional one-camera clip set for that duplicate file.

Duplicate timestamp count is the number of timestamps with at least one duplicate timestamp-camera pair, not the number of duplicate files.

## Clip grouping and sort order

Clip sets are sorted by start time, then timestamp string, then deterministic file paths. The longest readable camera sets the duration. A file with only sound contributes no duration, however long the container claims it is. The command line uses the length of the video track, falling back to the file length when the track has none. The app uses the length of the file, which sound can make longer. When no camera has a length, both the app and the CLI assume 60 s. The CLI names such sets in its plan and marks them with `duration_assumed` in the dry-run manifest.

In a sparse recording below 12 fps, pictures can be stored out of order. If the last picture starts at or beyond the declared end, both use its time plus the usual picture length, within the ten-minute limit. Use the picture's presentation time on the clip's clock. For example, a picture at 12.2 s in the media can appear at 11.8 s in a 12 s clip. FFmpeg applies the edit list. The app maps the sample cursor's media time through the track's edit list, preserving any gap before the first picture. It extends the length only for a single stretch of media at normal speed with no trailing edit. See the reordered cases in `picture_coverage.json`.

Clips are about one minute long. Neither side believes a declared length of more than 10 minutes (600 s; `MAX_CLIP_SECONDS`, `ClipLengthRule.maxClipSeconds`), because one damaged clip would otherwise decide the length of the timeline or the movie; exactly 10 minutes is still believed. Only the length is ignored: the pictures of such a clip are shown for as long as they last, its size and frame rate count, and it does not lengthen its set. Where only the sound makes a file longer than that, both take the length of the pictures. When no camera of a set has another length, the set counts as 60 s. The command line says so, and reads no lengths of clip sets that start 10 minutes or more before the requested range.

The app reads every length during the scan. The command line reads them while it plans, also for `--dry-run` and `--dry-run-json`; there is no plan without FFprobe. A clip that FFprobe gives no answer for, as opposed to one it rejects, stops the run when its clip set is in the requested range.

The app reports time recorded more than once as the measured overlap of the clip sets. An overlap of up to one second is ordinary and not reported, because names hold whole seconds and a clip often lasts a little longer than its minute. The same second is the limit below which neither side reports a gap.

## Selection

Pinned by `fixtures/domain/selection.json`. A selected clip set carries the seconds from its own start at which the selection begins and ends in it (`trim_start`, `trim_end`). Time between clip sets that no clip covers is not in the movie, in the app as on the command line.

Intentional adapter difference: the app selects on its timeline, where clip sets follow each other in the order above without gaps. The command line selects a range of clock time. The two give the same movie for the same moments unless clip sets overlap. Where they do, each second of the app's timeline belongs to one clip set, so 20 s selected are 20 s of movie; a clock range takes that range from every clip set that covers it, one after the other, so 20 s covered twice are 40 s of movie.

## Events

An event is a folder below the source that holds an `event.json`, found with the rules for hidden folders and links from **Clip file discovery**. `RecentClips` holds rolling footage and is not an event. The app also lists a folder directly inside `SentryClips` or `SavedClips` that holds recordings but no `event.json`. Intentional adapter difference: the app opens an event in its footage, so it lists only folders with at least one recording; the command line lists the others too. An `event.json` that is a link, is not a regular file, is larger than 64 KB or cannot be parsed gives no trigger time.

- `timestamp` is the trigger time, as `YYYY-MM-DDTHH:MM:SS`, `YYYY-MM-DD_HH-MM-SS` or `YYYY-MM-DDTHH:MM`, on the same clock as the clip names. A time that came twice means, in the app, the instant nearest to the clip sets of the event (zero inside one, else the time to its nearest edge), and the second when both are equally near, as for clips. The clip sets of an event are those that its own recordings belong to: each recording counts for the pass it was recorded in (**Recording time**), also when its clip set shows another copy, so the size of a copy never moves the trigger. The command line takes a window around both instants (**Recording time**), which with footage from one pass gives the same moments. `reason`, `city` and `street` are text; `est_lat` and `est_lon` are numbers or text that holds a number.
- An event without a trigger time stays in the list. The app opens it at the start of its first clip; the command line refuses to centre a range on it (`--event`).
- Events with a trigger time are sorted by it. The command line puts the others last.

`expected_events` in a shared case lists the folder, trigger time and reason of each recorded event. Both implementations must give these; what else a list shows is its own. In a case with a time zone, `app_trigger_utc` gives the trigger instant in the app. It is null for a missing trigger or an event without recordings in its folder.

## Layout selection

Layouts use the canonical camera order from **Camera vocabulary**. The three profiles are:

`legacy4` / forced 4-camera uses `front, back, left_repeater, right_repeater` in a two-by-two layout.

`sixcam` / forced 6-camera uses `front, back, left side, right side, left_pillar, right_pillar` in a two-by-three layout, filled row by row. Six-camera cars write `left_repeater` and `right_repeater`, so these are the side cameras. Where the footage has `left` or `right` and not the repeater of that side, as in some older folders, that camera takes the side cell. With neither, the side cell belongs to the repeater, or to `left`/`right` when only the other one of the pair was recorded.

`auto` chooses the 6-camera layout when `left_pillar` or `right_pillar` is present, or when `left` or `right` is present without the repeater of its side. Otherwise it chooses the 4-camera layout.

"Present" means a file in at least one of the **selected** clip sets, not anywhere in the source: a four-camera range of a library that also holds six-camera recordings gets the 4-camera layout with both repeaters. Cameras that are switched off in the app still count, so the grid does not change with the switches. The app decides the layout once, in `CameraLayoutPlan`; the movie, the export plan, the camera switches and the preview all follow it. Pinned by `fixtures/domain/selected_grid.json`.

Layout plans expose a requested profile, expected cameras, render order, hidden cameras, canvas size, and cell rectangles. Missing expected cameras render as black placeholders. Present cameras outside the selected profile are listed as hidden cameras instead of silently changing the grid. When a selection has both `left` and `left_repeater`, the repeater is shown and `left` is recorded as hidden; the right side follows the same rule.

Cell sizes come from the largest width and height of each camera over all selected clips. A clip that cannot be read has no size; without any size a camera takes the largest known one, and 1280 x 960 applies only when no clip gives a size. A column width or row height that comes out odd, as a pixel shape can make it (64 pixels at 4:3 show as 85), becomes the next even number, because 4:2:0 video has one colour sample per two pixels. The size of the picture itself is not changed: it is fitted into the even cell.

Hardware encoders take at most 8192 pixels per side. A canvas of even cells with a longer side is scaled down as a whole: every column width and row height becomes `size * 8192 / longest side` in whole numbers, rounded down to an even one. The export plan of both implementations names the size before scaling. The H.264 and H.265 encoders of a device can take less than that. The app asks the encoder of the chosen codec by encoding one picture, because an iPad starts an encoder with any size and refuses only the first picture. It scales the canvas down to the first size it accepts, in steps of 512 pixels from 7680 to 2048, and says so in the plan; where the encoder does not take even 1280 x 720, or gives no answer within 3 seconds, that says nothing about the size and the canvas stays. A canvas of up to 4096 pixels per side and 4096 x 2304 pixels in all is not asked about. Pinned by `fixtures/domain/canvas_limit.json`.

The app exports Evidence HEVC (shown as H.265, the default) or Evidence H.264, both as `.mp4`; people choose the codec. The portable CLI exposes `evidence-hevc` as the app-style default plus its existing ffmpeg adapters (`lossless`, `quality`, `review`, `share`) unless a fixture explicitly expands the shared contract.

## Export frame rate

Both renderers resolve one constant export rate for the whole movie with the same rule. Pinned by `fixtures/domain/frame_rate.json`, `tests/test_frame_rate.py` and `ExportFrameRateTests`.

- Every readable clip of a rendered camera in the selected clip sets contributes its declared rate (`avg_frame_rate`, else `r_frame_rate` in the CLI; the indexed or nominal rate in the app). A missing rate is simply not a candidate.
- A rate is accepted when it is finite and between 12 and 60 fps inclusive. Anything else is ignored.
- The export rate is the highest accepted rate, rounded half up to three decimals. Order of cameras or clip sets never matters. The slower sources repeat a sample; no source sample is skipped.
- With no accepted rate the export uses 36.027 fps, the Tesla nominal rate. The app no longer falls back to 30.
- The CLI dry-run manifest keeps `fps` and adds a `frame_rate` object (`fps`, `source` of `metadata` or `default`, `mixed`, `accepted_rates`, `ignored_sources`, `policy`). Schema version stays 1.

Intentional adapter difference: the app renders one continuous frame sequence at `index / fps`. The CLI encodes one part per clip set and joins them, so each part gets the difference of the rounded cumulative frame positions (`part_frame_counts`). A part or a joined movie with fewer frames than that is not published; black cells are frames as well. The joined movie therefore follows the selected intervals to within half a frame instead of gaining up to a frame per part. Genuine gaps between clip sets are not rendered by either path. The app rounds the length of the whole movie up to a whole frame, the CLI rounds it half up: 10 s at 36.027 fps are 361 frames in the app and 360 on the command line.

The half frame does not hold for parts shorter than a frame. Every part has at least one frame and is cut at least one frame long for that, so such a part can take a frame more than its share. Later parts give the frame back as far as they are long enough for that. What they do not give back makes the movie longer than the selection, by up to a frame for each part that is shorter than one: 1 s and then 0.004 s at 25 fps give 25 and 1 frames, 26 in all, for 25.1. The one frame shows the picture that is on screen when the part starts. The app has no parts and never adds more than the rest of one frame. Every camera of a part gets the same number of frames, so the cameras stay in step. Pinned by `fixtures/domain/part_frames.json` and `tests/test_frame_rate.py`.

## Camera endpoints

No renderer may show a camera's last picture indefinitely after that camera's footage ends, is absent, unreadable or fails. A camera is covered from the start of its clip to the end of its last sample plus the **normal end grace of 0.25 s** (`grace_seconds` in `fixtures/domain/end_grace.json`); beyond that its cell is black while the other cameras keep playing and the movie keeps its full duration. Warnings name the camera and the interval on the movie's clock.

The preview and both exporters measure the first picture from the start of the clip. A picture that comes up to 0.25 s late fills that small offset. A later start is black until the first picture and is reported. A trim never restarts this allowance. A frame that begins inside a known gap is black even when the next picture comes less than half a frame later. Between two pictures the trim opens on the one already on screen. The shared cases are in `picture_coverage.json`. The system hands out black pictures of its own for the empty time in front of a late track. The app takes the time of the first real picture from the track and skips them.

Rounding the last sample's duration must never add a frame to the hold. For example, at 20 fps the last picture at 7.65 s ends at 7.70 s and the frame at 7.95 s is black. When the app reports a loss found during rendering, it uses the next frame's timestamp on the movie clock as the exclusive end of each black frame.

Normal end grace: real clip sets routinely differ per camera by tens of milliseconds (for example 60.03 s front, 59.98 s repeater), and a black frame at every clip boundary would be a visible regression. A stream that ends early therefore holds its last valid sample for 0.25 s past its own end as an ordinary sample hold, which is not reported as a gap. Past the grace the cell is black and the interval (starting at end + 0.25 s) is reported. Truncated or unreadable streams follow the same rule from the point where decoding actually stopped. A camera 0.05 s short is held to the end; one 1.0 s short is black from 0.25 s after its end. The end of the grace is exclusive in the preview, both exports and the plan: a camera that ends at 9 s has its picture until just before 9.25 s and none at 9.25 s, whether that end comes from the index or was seen while decoding.

- App: decoders hold a sample only for its own duration once the reader has ended or failed (`ExportSampleHold`), and never longer than a picture normally lasts in that clip. The planner stops requesting a camera 0.25 s after its indexed end. Gaps known up front (absent, unreadable, shorter than the clip set by more than the 0.25 s grace) are reported in preflight and the export log; losses found while decoding (truncated or damaged media, a late start, a picture that cannot be used) are reported in the log after the render, in the result of the export and, with the planned gaps, in the evidence manifest. Every black frame is in the plan or in that report, also when a camera stops less than the grace before its indexed end. The log gives the end of the last sample, without the grace.
- Start of a clip (CLI): the pictures come at the time the file gives them, also when the whole file starts late. The first picture fills up to 0.25 s before it. A later start is black until the first picture and is reported, in the plan too when the index states it.
- App, redraw after a GPU failure: the frame is drawn again on the CPU with every camera that had a picture. If one of them cannot be drawn again, the export stops and keeps what was rendered before, instead of showing a black cell for a good recording.
- A hole is black until the next picture. The preview and both exports take the lower median of positive intervals between pictures in presentation order, ignoring gaps over one second (with a millisecond for rounding). With no usable interval the usual length is 1/12 s. A picture before a gap lasts for this usual length plus the grace, at most 1.25 s. A shorter last sample ends at its actual end plus the grace. A trim never restarts the hold. Shared cases including a slow pair and uneven spacing are in `picture_coverage.json`.
- The app measures spacing from the track only when a gap is possible. The preview and both exports use `ClipPictureReader`. The export reports a missing interval as `hole` and the preview says that there is no picture.
- App, pictures in another file: a QuickTime movie can refer to samples in a second file. The app never follows such a reference; the clip counts as unreadable.
- The app keeps a camera black if the scan could not read its clip. A new scan can bring the picture back. If the file disappears, this alone does not stop the export. The manifest still accounts for the clip, under `unreadable_clips` when it could not be hashed.
- If a clip the scan could read fails during rendering and has gone from disk, the app stops and keeps the partial movie. It reports the missing recording. When a damaged clip is still present the camera stays black.
- CLI holes: when the pictures of a clip stop and go on later, the camera holds the last picture for its usual length plus the grace, is black until the next picture and is reported like the other gaps. The same holds after the last picture, whatever length the file states for that picture or for the track. The CLI finds holes by the times of the stored pictures and, in a clip that logs errors, by the pictures that decode. There is no limit on their number: every picture between two holes is shown. A filter graph that is too long for a command line goes to FFmpeg in a file.
- Each CLI camera is overlaid on black for the part duration. The resampler reads up to one hold before the trim and drops the extra frames after padding. The overlay stops at the camera end plus the grace. A trim inside the hold shows the remaining fraction of it, even if the picture itself is before the trim. No picture after the cut moves. The shared cuts are in `end_grace.json`. Missing and unreadable cameras stay black.

## Orientation, pixel aspect and colour

Pinned by `fixtures/domain/presentation_size.json`, `tests/test_orientation_colour.py`, `PresentationSizeTests` and `ExportOrientationColourTests`; numbers in [orientation-colour-measurements.md](orientation-colour-measurements.md).

- **Orientation is applied once.** Rotation and reflection use the display matrix. For whole quarter turns the CLI uses FFmpeg autorotation. For other angles it reads the precise matrix, mirrors when needed and rotates the picture into the full upright rectangle. The app uses the same rectangle in the index, export plan, paused image, playback and both export decoders. A 320 by 180 clip turned 45 degrees occupies 354 by 354 pixels.
- **Pixels are square.** A sample aspect ratio above 1:1 widens the picture. A ratio below 1:1 makes it taller. Keep fractional sizes through the rotation, then round each side of the bounding rectangle to the nearest whole pixel with ties to even. Mirroring leaves the size unchanged. A file without a usable size counts as unknown. The CLI leaves a size with a side longer than 8192 pixels out of the layout.
- **Planning uses the displayed size.** Cell and canvas sizes come from the displayed size of the picture, not the stored size. The CLI used the stored width and height, so a rotated clip got a cell of the wrong shape; it now probes rotation and sample aspect ratio (`presentation_dimensions`).
- **Full-frame fit is unchanged.** Each picture is aspect-fitted into its cell without cropping, centred, with black padding; cell layout and camera order are unchanged. Captions and overlays use the cell rectangle and so follow the displayed picture. No shared layout fixture changed.
- **Output colour is limited-range BT.709 SDR.** Primaries, transfer and matrix BT.709, video range (black Y=16, white Y=235 in the file), 8-bit 4:2:0 in HEVC and H.264, all tagged. Every source is converted to it from its own tags: BT.601 and full-range sources are converted, a source with no tags is taken as BT.709 (what players assume for HD). Transfer is not converted, so the policy covers SDR only; HDR (PQ/HLG) and BT.2020 sources are unsupported and unmeasured.
- **Deliberate differences.** Native decoding of YUV to RGB uses AVFoundation and its resolution of the file's tags; the CLI converts in FFmpeg's scaler (the two agree within 3/255 on the measured patches). Native frames are composited in 8-bit BGRA (the CPU path draws in sRGB-labelled memory, which is an identity on the values); the CLI stays in YUV. The CLI resamples with Lanczos and the native exporter with bilinear sampling (see the #37 report). FFmpeg releases take different matrices for a source without tags (6.1 takes BT.601), so the CLI labels such a source BT.709 before anything converts it.

## Telemetry readings (app only)

The preview, the native HUD and the evidence files read telemetry through one rule (`TelemetrySource`, `TelemetryReading`); the CLI has no telemetry overlay.

- Source: the clip of the first camera in the order front, back, left_repeater, right_repeater, left, right, left_pillar, right_pillar. Cameras whose clip failed to probe are used only when nothing readable remains. Dictionary order never decides.
- Instant: a reading is looked up at the seconds from the clip's start on the source clock; the sample's date is the clip date plus the sample's own time, shown in the zone the footage was indexed in (the evidence time zone), not the device's current zone. The engraved clock carries the offset (`2026-10-25  01:30:00 +01:00`), because one hour comes twice in autumn.
- Status: `pending` (still reading), `unavailable` (no source, no samples), `unreadable` (the app cannot read telemetry from this file: H.265 video that holds data in a form the app does not know and no reading, or a damaged file, also one that is damaged before its first reading), `current` (timed by the file, nearest sample within 1.0 s), `estimated` (the file has no time for this sample; spacing is nominal, one picture at 36.027 fps) and `stale` (nearest sample more than 1.0 s away). Only `current` is shown without a caveat.
- Validity: non-finite numbers are missing, never 0; a genuine 0 stays 0. A coordinate at 0,0 or out of range is "No GPS", and a heading without a usable coordinate is missing. A gear or driver-assistance number the app does not know is "Unknown", never Park or off. Speed is stored in m/s by the file, shown as km/h or mph (x 0.621371); the first unit follows the region of the device. Acceleration is stored in m/s² and shown in g (divided by 9.80665).
- Evidence files list only real samples with their own timestamps, so gaps stay visible as gaps; estimated timing is flagged per row and counted in the manifest, and so are readings timed after the end of their clip and clips that could not be read.

## Output naming and conflicts

Default CLI output names use:

```text
tescam_MODE_START_to_END.mp4
```

where `START` and `END` are contract timestamps. A directory output argument receives the default filename. A CLI output path with another movie ending (`.mov`, `.m4v`, `.mkv`, `.avi`, `.webm`, `.mpg`, `.mpeg`) gets `.mp4` instead; any other path that does not end in `.mp4` gets `.mp4` added.

Intentional adapter difference: the app names the codec at the end instead of a mode, `tescam_START_to_END_evidence_hevc.mp4` for the default, and always looks for a free name: `-2`, `-3` and so on up to `-999`, then a random suffix. The app also writes the start of the selection, with its offset, into the movie as its creation date, so that it survives a new name. The place is never written. The policies below belong to the command line.

Output conflicts are handled by policy:

`unique` appends `-2`, `-3`, and so on before the extension.

`overwrite` uses the requested path and lets the export path replace the file.

`error` fails before export work starts.

## Dry-run manifest

Dry-run manifests are JSON objects with `schema_version: 1`. They are intended for fixture parity checks and user-visible preflight output. They include scan summary, duplicate counts, selected range, selected clip sets, layout, dimensions, output path, duplicate policy, output conflict policy, and telemetry capability notes. The additive `coverage` object lists the unreadable clips of the rendered cameras and black camera intervals on the movie's clock, and `tools` names the CLI and FFmpeg versions.

Telemetry notes are explicit because the app and CLI intentionally differ here: the native app can burn timestamp, speed, AP, pedal/brake, steering, heading, and position into exports, while the dependency-light CLI does not inspect SEI metadata or render telemetry overlays.

Both Swift and Python implementations must keep the fixture cases under `fixtures/domain/cases` passing before domain behavior changes are accepted.

## Maintaining fixtures

Fixtures under `fixtures/domain/cases/*.json` are the source of truth.
Each fixture carries these expected blocks:

- `expected_scan`; keyed by every duplicate policy
  (`merge-by-time`, `prefer-newest`, `keep-all`; the app checks
  `merge-by-time` only); locks `scan_manifest`
  output minus the `schema_version` / `type` envelope
- `expected_layout`; keyed by every profile (`auto`, `legacy4`,
  `sixcam`); locks `layout_manifest` output for that profile
- `expected_selection`; keyed by every duplicate policy; locks
  `selected_sets_manifest` after running `select_in_windows` over the
  scanned clip-sets
- `expected_time`; for cases with a `time_zone`: the instant at which each
  clip set starts
- `expected_events`; for cases with `event_files`: the recorded events
- `expected_output`; the app's default filename for the whole case, and
  locks `apply_output_conflict_policy` against the
  default filename derived from the fixture's natural clip range:
  the three-step `unique` cascade, the `overwrite` resolution, and the
  typed `RuntimeError` raised by the `error` policy

Authoring a new fixture only requires a minimal skeleton:

```json
{
  "name": "my_fixture",
  "description": "...",
  "schema_version": 1,
  "files": [
    {"path": "SavedClips/2026-01-01_00-00-00-front.mp4"}
  ]
}
```

The files hold no media. A file is taken as a readable clip of 60 s unless it
says otherwise with `"duration": 20.0` or `"readable": false`; `mtime` sets its
modification time and `"size"` its size in bytes. `"time_zone": "Europe/London"` on the case sets the zone of
the names, and `event_files` lists each `event.json` with its content.

Drop it under `fixtures/domain/cases/` and run:

```bash
PYTHONPATH=. python3 script/regen_fixtures.py
PYTHONPATH=. python3 script/regen_fixtures.py --write
python3 -m unittest tests.test_domain_contract
```

The first command prints what differs and changes nothing. `--write` stores
whatever the Python code gives, right or wrong, so check every difference
against this document before you use it. `fixtures/domain/selection.json` and the
other files beside `cases/` are written by hand.

The matching parity tests are:

- `test_shared_cases_hold_for_the_command_line` (every block)
- `test_shared_ranges_select_the_same_stretches` (`selection.json`)
- `test_the_grid_follows_the_selected_clip_sets` (`selected_grid.json`)
- `test_short_parts_get_the_frames_of_the_shared_cases` in `tests/test_frame_rate.py` (`part_frames.json`)

`tests/test_scanner.py` pins the choice between copies and the clock-change
rules a second time with expectations written by hand.

Native parity runs the app's own scan, timeline and export naming:

- `DomainFixtureParityTests` (scan, start instants, selection, `selection.json`,
  `selected_grid.json`, default filename and suffixes, recorded events)
- `sharedLayoutFixturesMatchNativeLayoutPlan` in `TescamTests/TescamTests.swift`
- `theMovieLengthOfShortStretchesMatchesTheSharedCases` in `TescamTests/ExportFrameRateTests.swift` (`part_frames.json`)

## Implementation ownership

Python owns the portable CLI scan, plan, and ffmpeg render adapters. Swift owns the native app scan, timeline, preview, preflight, and native export path. Shared fixtures are the source of truth when behavior overlaps.
