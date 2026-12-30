# Changelog

Tescam for iPhone, iPad and Mac. Versions follow calendar versioning (year.month.patch) from 2026.12.0.

## Unreleased

### Fixed

- A clip that could not be read when the source was opened stays black in the exported video, as in the preview and in the plan. When its file could be read again by then, the export showed it.
- An export cannot replace any file in the folder of a source that was opened after the export was prepared, nor can its retry or the renaming of its partial video.
- A typed clock time in a gap of a second or less between two clips is refused, like in a longer gap; it moved the range to other footage.
- A clock time typed for the hour that comes twice in autumn finds the pass that was recorded. When both were, Tescam says so and gives the two positions; a time that the clocks skipped in spring is refused.
- A time typed in the In or Out field and not applied yet no longer carries over to the next recording that is opened.
- Pausing sets the clock, the vehicle readings and the In and Out buttons to the picture on screen; they could be several frames behind it, most of all at 4x. iPhone and iPad also save that position when Tescam leaves the screen.
- After a reload, the event list shows a picture that was replaced or repaired in the same folder; it could keep the earlier one, or none.
- For small videos, the export controls showed the engraved telemetry panel less tall than it is drawn; the diagram and the stated size now match the video.
- Vehicle readings of H.264 clips with short unit lengths are read, and a clip with a part that cannot be read is named as incomplete, also when it gave no reading at all and the selection is a second or shorter.
- In a clip without an index, as a power loss leaves it, a picture without a reading now takes its time too. The readings after it were shown and written to the evidence files too early.
- The timeline of a recording shorter than one second ends where the footage ends, so a range can no longer be dragged past it.
- Where recordings overlap, each end of the export range shows its own clock time while it is dragged, and the timeline names the right day around midnight.
- On the Mac, closing the details popover with its Vehicle section open stops reading the telemetry of the clips that follow. It is read again when the popover opens.
- On iPhone and iPad, videos and partial videos of an earlier launch can be opened, shared and deleted from the first screen; they were listed only once a recording or the Demo was open.
- A folder name with a line break, or with a comma or quotation mark followed by a combining accent, no longer splits a row or adds a column in the telemetry CSV.
- The speed and position of an H.264 recording whose pictures are cut into several slices are shown at their own time; each slice counted as a picture, so the readings fell behind the footage.
- A preview picture that was still being prepared when an export started, or when Tescam left the screen, no longer takes its memory back afterwards.
- A paused picture in a small tile could stay wrong after the graphics hardware refused one draw. It is now drawn again, and the attempts end when the hardware stays unavailable.
- When the system refuses the graphics memory for the preview, the app no longer quits. It says that the preview is unavailable and offers to try again.
- An event recorded in the hour that comes twice in autumn opens at its own moment; it could open an hour late, or an hour early when another folder held a larger copy of its recording.
- A folder without usable clips in which something could not be read is no longer called a folder without recordings: Tescam names what it could not read. While a folder is scanned, the count of clips no longer goes back.
- A file that holds only sound no longer lengthens the timeline or the command line's movie; it counts as a clip that cannot be read.
- The result of an export points to the manifest only when one was written, and no longer says that a recording had no telemetry or position after its CSV or GPX file was moved.
- Stopping while the evidence files are written no longer promises that none are left: a telemetry CSV or GPX track can stay without its manifest.
- On the Mac, the controls under the player scroll when notices or a small screen leave too little height for them; the last rows were cut off.
- The last picture of a recording with more than 30 frames per second can be selected and saved; dragging or stepping to the end stopped one picture or more before it.
- When Tescam cannot save its access to one of several opened folders, it says so at once and at the next launch. That launch showed the other folders as if they were the whole recording.
- The note about the time zone of evidence files says when all times use one fixed offset, because a clip is named with an hour that the clock change skipped. It named the device's time zone, which those times do not follow.
- The command line keeps the last picture for the remainder of its quarter-second hold when a range starts just after the camera ends. The video now matches the plan.
- The preview turns a camera that ended early black at the same moment as the export.
- When a camera stops up to a quarter of a second before the end its file states, the export result, the log and the evidence manifest now name its black frames; they were left out.
- Tescam and the command line no longer take long gaps for the usual time between pictures in a sparse recording. An old picture stays for at most 1.25 s, and in an ordinary clip for about 0.3 s, before the camera turns black.
- A recording whose picture shows with an odd width or height gets a cell of the next even size. The command line stopped without a movie on one; Tescam and the command line plan the same size.
- The command line stops at an empty `--start` or `--end`; it used to take the option as left out and export more than was asked for.
- An export that is blocked before it starts has a log of its own. Its lines used to be added to the log of the export before it.
- When every original clip was copied but the new folder could not be renamed, Tescam said that nothing was copied. It now names the folder that holds the checked copies.
- A video that iPhone and iPad offer again after a relaunch no longer looks free of warnings. The result says that they were not kept, or points to the manifest when there is one.
- Save picture could save the frame before a gap while the camera showed none. It now saves only what the paused camera shows, and says when the recording has no picture at that time.
- A paused camera could stay black after a seek when the preview was drawn twice at that moment.
- The command line compares every part with the planned number of frames and stops when one is short. It only compared the joined movie with its parts, so a short part went unnoticed.
- The command line covered good pictures with black after the hundredth gap in one clip, and FFmpeg could refuse a clip with fewer. Every picture between two gaps is now in the movie.
- A long export is no longer lost when the drive fills up or the device stops the encoder. What was written up to about ten seconds before is kept as a partial video; an export that fails in its first seconds still leaves nothing.
- When the command line rendered a part again because pictures did not decode, it kept FFmpeg's errors of that second render to itself. It now reports them, looks at the other cameras of the part as well, and shows what they lost as black.
- A clip turned by an angle other than a quarter turn got a cell of the wrong shape. Its cell now has the size of its picture, in the app and on the command line.
- iPhone and iPad stay awake while original clips are copied. When Tescam leaves the screen for too long the copy stops, removes its unfinished folder and says so.
- Stopping the command line while it checked clips could still start one more check and wait for it, on a slow drive for minutes. Nothing new starts now, and a check that does not end within three seconds is ended by force.
- When a drive holds the same clip twice, Tescam and the command line use the larger of two equally long copies, so a copy that was cut off no longer wins over the whole one.
- Stopping an export with engraved telemetry waited until the telemetry of the whole clip was read, which takes long on a slow drive. It now stops before the next unit and leaves the clip readable for a retry.
- After Save to Files, Tescam compares the size of the saved video with its own copy before it deletes that one, and keeps it when they differ.
- The command line stopped with an error, or left a frame out, when the range touched a clip for less than about half a frame. Such a clip now gives its one frame.
- Exports of six-camera recordings from newer cars use less than half the memory for their frames, and an H.265 video is made smaller when the device cannot encode the full size.
- A picture that was still being read when another recording was opened no longer asks where to save it, and no longer fails without a reason.
- An H.264 export of such a recording stopped at once on an iPad, which accepts the full size and then refuses the first picture. Tescam now tries one picture first and makes the video as large as the device encodes.
- On macOS and Linux, the command line can join its parts in a work folder with a backslash in its name; it stopped after the last part.
- A damaged clip that claims to be longer than ten minutes no longer stretches the timeline; its pictures are still shown. The command line already ignored such a length.
- After twenty gaps in one clip, the export result and the evidence manifest called everything up to the last gap missing, also the pictures that the video shows. Every gap is now listed by itself, with its own reason.
- Tescam could freeze when the answer of the remote switch for statistics was stored at the wrong moment (magrathean-stats 0.5.3).
- The command line explains that `--pre` and `--post` are too short instead of stopping with an internal error when they round to nothing.

### Changed

- The command line package needs Python 3.11 or newer; 3.9 and 3.10 no longer get security fixes.
- Queued usage counts stop being sent as soon as the remote switch closes or the queue is deleted (magrathean-stats 0.5.2).
- The command line asks its questions on standard error when `--dry-run-json` writes to standard output, so that output is always valid JSON.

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
