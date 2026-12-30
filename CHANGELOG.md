# Changelog

Tescam for iPhone, iPad and Mac. Versions follow calendar versioning (year.month.patch) from 2026.12.0.

## Unreleased

### Fixed

- The preview, Save Picture and export agree on when a camera goes black. A short delay at the end still gets a quarter of a second of the last picture, even when the selection starts inside that time. A clip the scan could not read stays black until a new scan can read it.
- Gaps in sparse footage no longer make a picture linger. A cut inside a gap stays black until the next picture arrives. The movie keeps the pictures between gaps, however many there are. The result and evidence manifest include each missing interval, even when a camera ends only slightly earlier than its file says.
- The app and command line allow room for a rotated or mirrored picture, including one turned part of a quarter turn. They round odd cell sizes up to even dimensions.
- A sound-only file no longer adds time to the recording. A damaged clip that claims to last over ten minutes no longer stretches the timeline. When copies have the same duration, the larger file wins.
- Dragging and stepping reach the last picture even above 30 frames per second. Pausing updates the clock, vehicle readings and trim controls to match that picture. iPhone and iPad also remember the position when the app leaves the screen.
- A typed time must belong to the recording, even in a gap shorter than a second. In and Out follow their own clock times when recordings overlap. Midnight labels follow the recording day and a selection cannot extend past a subsecond clip.
- Events in a repeated autumn hour open on the recorded occurrence, even when another folder holds a larger copy. If a typed time could mean either occurrence, the app gives both positions. It rejects a time skipped in spring. Evidence notes identify any fixed time offset used.
- Opening another recording clears unfinished time edits and dismisses outstanding picture requests for the previous recording. Reloading refreshes event pictures that have been repaired or replaced.
- Scanning reports unreadable items and keeps its progress count moving forwards. When the app cannot remember a folder, it identifies the folder now and at the next launch.
- A paused preview recovers after a repeated seek or a failed draw. If the graphics hardware cannot set up the preview, the app offers another attempt. Work left over from a previous preview no longer takes memory back.
- On a small Mac screen the controls below the player scroll when they need more room. Closing the Vehicle details stops reading ahead until the readings are needed again.
- Telemetry stays in time when a picture has several slices or a damaged recording has no index. The reader also recognises short H.264 length fields. Incomplete readings are identified even on a short selection with no usable readings.
- The export plan shows how much of the engraved panel fits on a small video. A stop request can interrupt the telemetry read while the panel is being prepared.
- A source that takes over a minute to answer stops the export. After Stop, Tescam allows a load or the video encoder up to 15 seconds to answer. A movie the encoder could not finish stays out of your results.
- A long export can keep a partial video if the drive fills or the encoder stops. Up to about ten seconds of recent footage may be lost. A failure in the first few seconds can still leave no video.
- Six-camera exports need less frame memory. For both H.265 and H.264 the app tries a picture before rendering and reduces the size if the device cannot encode the full grid.
- Each export attempt has its own log, including one blocked before it starts. The result lists the files actually written, including a CSV or GPX left by a stopped export. Telemetry CSV rows preserve folder names with line breaks or punctuation followed by a combining accent.
- After a relaunch on iPhone and iPad, Finished Videos on the first screen lets you save, share or delete a video without opening recordings. The result points to the manifest when one exists and says when earlier warnings are unavailable.
- Save to Files compares the size of the saved video with the temporary copy before removing it. iPhone and iPad stay awake while copying original clips. An interrupted copy reports what happened, and a failed final rename leaves the checked copies in the folder named in the message.
- The command line rejects empty `--start` and `--end` arguments and explains when `--pre` and `--post` round to an empty range. Each positive part gets at least one frame. A part shorter than its plan stops the join.
- The command line can join parts in a folder containing a backslash on macOS and Linux. A render retry now reports further decoding problems and preserves the pictures that can still be shown.
- Stopping command-line checks on a slow drive prevents further checks from starting. A check that has not stopped after three seconds is ended forcibly.
- Tescam could freeze while saving the remote switch for statistics. The fix is in magrathean-stats 0.5.3.

### Changed

- The app writes the evidence manifest faster for long recordings with many clips.
- The command line package requires Python 3.11 or newer.
- With `--dry-run-json` the command line writes questions to standard error so standard output contains only JSON.
- Queued usage counts stop being sent as soon as the remote switch closes or the queue is deleted (magrathean-stats 0.5.2).

## 2027.1.1 (build 15)

### Fixed

- Switching between recordings could leave the previous recording's frames on screen; frames, telemetry and pending work now follow the loaded recording.
- Seeking backwards settles on the right frame for every camera, scrubbing no longer flashes black, and a camera that ends early or cannot be decoded is shown as such instead of freezing.
- Exports no longer hold a stale picture past a camera's footage, keep rotated and mirrored clips upright, keep colours consistent, keep the same frame rate rules in the app and the command line, and use bounded memory on long recordings.
- A selection inside overlapping recordings exports exactly that passage; trim handles, typed times and presets are exact.
- Cancelling or quitting during an export keeps any partial movie and says so; a finished movie is never called saved before it is.

### Changed

- Clock jumps between recordings are marked on the timeline, with recorded time and clock span shown separately.
- Camera switches match the picture, a single camera can be expanded, and the iPhone, iPad and Mac layouts give the footage the space the controls leave.
- The planned export (length, size, cameras, warnings) is shown before rendering; on iPhone and iPad a result is "ready to save" until Files confirms it.
- A source menu and event browser on every device, Edit and Window menus on the Mac, and a clearer first launch and Demo, which no longer offers an export.
- Vehicle readings distinguish estimated, stale and missing values from real zeros; the engraved telemetry panel stays readable on a phone.
- The command line shows the footage that will play, missing cameras and what was actually written.

## 2027.1.0 (build 13)

### Fixed

- A crash from the playback speed setting calling itself until the stack overflowed.

### Added

- Crash reports go to Magrathean's own crash server (sentry-cocoa sending to a self-hosted GlitchTip) with
  no user, install or device identifier and no IP address. Reports are always on, with no setting in the app;
  only Magrathean's remote server switch can stop all uploads.
  Anonymous usage counts (opens per day and each export's camera count, codec, length bucket, overlay and result) go to Magrathean's own statistics server (Umami), never footage, places or car details.

### Changed

- Redesigned for iOS 27, iPadOS 27 and macOS 27 with the system's own components: a navigation bar with
  the camera count and duration, grouped controls, switches, a menu codec picker, standard and prominent
  buttons, and Liquid Glass bars that let the controls scroll beneath them.
- On iPhone the player and playback controls stay at the top while the controls scroll, and the Export
  button floats above them. While a time is typed, the player steps aside for the keyboard.
- The player takes the shape of the camera grid, so footage fills it without black bands.
- Export progress and its result open in a sheet you can watch or cancel; Share (iPhone and iPad) and
  Reveal File (Mac) sit in it.
- On the Mac the event browser runs the full height of the window, and the clip information is no
  longer cut off at the default window size.
- Empty and loading states use the system's own empty-state view.

### Added

- New App Store screenshots for iPhone, iPad and Mac, made from synthetic road footage with
  `script/make_store_demo_footage.py`.

## 2026.12.0 (build 11)

- Moved to calendar versioning. No change in behaviour from 1.1.

## 1.1 (build 9)

- Evidence files: an export option that writes, next to each export, a manifest with SHA-256
  fingerprints of the source clips and the exported video, plus the telemetry as CSV and GPX when the
  recording has it.
