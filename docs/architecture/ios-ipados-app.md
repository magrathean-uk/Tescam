# iOS / iPadOS App

Goal: ship a proper portrait-first iPhone + iPad app from the **same core** as the
macOS app, with a native touch UI, correct Dynamic Island / safe-area handling, and
the Teslatlas visual language: no changes to the shared engine.

Read first:
- `Tescam/ContentView.swift`: the whole cross-platform view tree.
- `Tescam/Utils.swift`: `TescamTheme` design tokens + `TescamSceneBackground`.
- `Tescam/IPadMain.swift`: the iOS `@main` scene.
- `Tescam/Main.swift`: the macOS AppKit entry.
- `Tescam/Tescam_iPad_Info.plist`: orientation and the other properties of the app.

## Shape

Two app targets, two entry points, one shared core:

- **macOS**: `Main.swift` (`NSApplication` + `AppDelegate`) → `ContentView` → `MacContentView`.
- **iOS / iPadOS**: `IPadMain.swift` (`@main struct TescamIPadApp: App`) → `ContentView` → `IOSContentView`.
- Both share `AppState` and the engine (`Indexer`, `PlaybackController`, `NativeExportController`,
  `MetalRenderer`, `TelemetryProcessor`, `Models`). The iOS UI binds to the existing `AppState`
  surface only: it adds **no** core API.

`ContentView` stays thin and forks by `#if os(iOS)` / `#if os(macOS)`; the two platforms
share the engine, not the view tree.

## iOS layout: one adaptive workspace

`IOSContentView` routes: indexing → `IndexingScreen`, empty → `OnboardingScreen`, else the
single adaptive **`IOSWorkspace`**. `IOSWorkspaceSizing.decide` chooses the arrangement by the
size of the picture each one leaves, not by size class or orientation. It uses the shape of the
whole camera grid, so opening one camera refits the picture but never swaps the arrangement, and it
leaves the keyboard out, so the workspace keeps its shape while a time is typed.

- **Stacked**: the system navigation bar carries the name of the open folder (or Demo) and a
  cameras · duration subtitle.
  Below it the player card (sized to the picture) and the transport row stay put, and a grouped
  `Form` scrolls under them: Timeline → Export range → Cameras → Export. **Export video** and the
  line that sums up the plan sit in a system bottom bar above the home indicator via
  `.safeAreaBar(edge: .bottom)`.
- **Side column**: a filling player on the left and the same form as a **control column** on the
  right, with the source menu, the events button and the transport pinned at its top and Export in
  its bottom bar. The navigation bar is hidden here so the picture keeps the whole height.

Both arrangements are one view tree with one form, so its scroll position and a field that is being
edited survive a change of window size.

- **Full screen**: the picture over everything else on black. A phone held sideways starts this way;
  the button beside the transport opens it everywhere else. A tap shows or hides the bars with the
  camera menu, position, transport and the way out (**Controls** on a phone held sideways, **Done**
  elsewhere). During playback the bars hide by themselves after five seconds, except with VoiceOver.
- **Typing a time**: the player and the Export bar step aside in the stacked arrangement, and every
  pinned control does on a phone held sideways. The row being typed in scrolls into view, and
  **Done** above the keyboard brings everything back.
- **Speed** is a menu with all six speeds beside the transport.
- **Events** open in a sheet. They become a sidebar only in a window so wide that the picture beside
  it is still at least 700 points wide, which no iPad screen reaches in landscape.
- **Notices** about a partial restore or a running scan are the first section of the form, and are
  repeated between the bars in full screen.

When the app leaves the foreground, `AppState.leaveForeground()` ends a drag that is under way, pauses
playback, which settles the playhead on the picture shown, and then saves the range, the playhead, the
cameras that are off, the codec and the telemetry switch. iOS may end the app in the background; the
next launch brings them back once the same folders have opened.
Positions are stored as a clip and a time inside it. A position whose clip is gone is dropped, and
the whole recording is selected. A folder that the user chooses starts with the whole recording and
all cameras; the codec and the telemetry switch stay as they are on screen.

When the system cannot save access to a folder, the current review can still use it.
The app keeps its path in local preferences with the source bookmarks so it can name the
folder on the next launch. Choose all the folders together again to restore access. Try Again
checks for missing bookmarked drives and keeps open folders available.

The old landscape-only dock (`IOSReviewWorkspace` / `IOSControlDock` / `IOSWorkspaceMetrics` /
`IOSClipSummaryBar` / `IOSClipDetailsSheet`) and the `IPadLandscapeLockScreen` "Rotate Device"
screen were **deleted**. Do not reintroduce a horizontally-scrolling control row: it pushed the
Export button off-screen and left dead space.

## Timeline and range

Both platforms use the same views (`TimelinePanel`, `RangePresets`, `TrimTimeField` in
`ContentView.swift`); only their measures differ.

- The **lane above the track** belongs to the playhead. The ends of the selection are dragged on the
  track itself and can be grabbed up to 32 points outside the selection (16 on the Mac). A tap on the
  track moves the playhead.
- The track shows events as dots, clock jumps as notched lines and each change of day as a thin line.
  Under it are **recorded clock times**, with the date where the footage has several days. Both follow
  the footage in the order it is shown, so clips that overlap at midnight go back to the earlier date.
  Positions counted from the start are in the In and Out fields and beside the playhead.
- A drag **slows down** as the pointer moves away from the track: half speed from 40 points, a quarter
  from 90, a tenth from 140. The label above the track gives the clock time, the position and the length.
  The clock time is the moment under that handle; an export and its evidence files keep the earliest and the
  latest moment of the selection, which differ from it where clips overlap.
- Recordings longer than 20 seconds have a **zoom** slider, down to ten seconds across the track. A bar
  beside it shows and moves the part on the track, which also follows the playhead.
- The range buttons select the whole timeline, the minute at the playhead, or 5 or 15 minutes around it.
- **In and Out** accept a position from the start (`0:12`, `1:05:30`) or the recorded date and time
  (`2026-12-23 14:32:00`). Hours, minutes and seconds without a date are a position, unless they lie past
  the end of the timeline and were recorded on exactly one day. A time without footage is refused, however
  short the gap, and the message names the next recording.
- A typed time in the hour that comes twice in autumn means the pass that was recorded. If both were, the
  message gives the position of each to enter instead. A time that the clocks skipped in spring is refused.
- `TrimTimeEntry`, owned by `AppState`, holds what is typed. Every export applies it first and stops if it
  is refused, so the range on screen is the range exported. Opening another recording forgets what is
  typed; a scan that fails keeps it.
- **Recorded**, the clock beside the picture, opens a date and time picker that moves the playhead. Where
  nothing was recorded it goes to the next recording and says so.

Playback time reaches only the small views that show it. Do not observe `PlaybackUIState` in the form or
the Mac dock: each tick would build all controls again.

## Safe area / Dynamic Island

- `IOSContentView` lays the workspace out in a `GeometryReader` with **no** `ignoresSafeArea`, so
  `proxy.size` is already the usable, island-free size. Only the scene background and the
  full-screen player leave the safe area, each with its **own** `ignoresSafeArea`. The full-screen
  picture still keeps clear of the sensor housing at the sides, which would cover part of a camera.
- Do **not** put the bleeding background as a `ZStack` sibling: a `ZStack` containing an
  `ignoresSafeArea()` child grows to full-screen and drags any `maxWidth/maxHeight: .infinity`
  content edge-to-edge, under the Island. And do **not** put `ignoresSafeArea()` on the
  GeometryReader: it zeroes `proxy.safeAreaInsets`.
- `statusBarHidden` is landscape-only (`verticalSizeClass == .compact`); portrait keeps it so the
  system reserves the Island region.
- **Not done, on purpose:** reclaiming the mirrored landscape safe-area strip on the non-Island
  short edge. iOS mirrors the Island inset onto both short edges and does not expose which physical
  edge the Island is on, so any heuristic risks sliding content under it. Left as the OS-reserved
  margin.

## Design system

Since the iOS 27 design pass (December 2026) the chrome is the system's own, on iOS and macOS:

- Navigation bar title and subtitle, grouped `Form` sections with system headers and footers,
  `Toggle` switches, a menu `Picker` for the codec, `.bordered` / `.borderedProminent` buttons and
  `.button`-style camera toggles. Controls in the content layer use standard styles; Liquid Glass is
  left to the bars, sheets, the floating Export button (`.glassProminent` in the bottom bar) and the
  buttons over the footage, as the HIG asks.
- Empty and loading states use `ContentUnavailableView` and `ProgressView`. Labels over the
  footage have a dark backing of their own, and so has **All cameras**, so both stay readable over
  bright frames.
- Export progress and its result are one system sheet (`exportStatusSheet`) on both platforms. It
  cannot be swiped away; its own buttons close it. The result starts with a picture from the video, its
  name, length, size and recorded time. On iPhone and iPad **Stop Export** stands below
  the progress and asks once before it stops.
- An export needs the app on screen: iOS allows no GPU work in the background. When the app leaves
  the screen, `stopForBackground` asks for background time and ends the export through the same path
  as a stop. It tries to keep the footage rendered so far as a partial movie. Outstanding loads and the
  writer have up to 15 seconds from Stop to answer. If the writer misses that deadline, its work folder
  stays separate from Finished Videos and the result says no partial movie was saved. Evidence files of
  a finished movie go on in background time.
  The movie is written in pieces (`NativeMovieWriter.pieceSeconds`), so it also plays up to the last
  whole piece when iOS stops the encoder first or the storage is full. A finished movie is in one piece.
- Copying original clips keeps the screen awake (`ScreenAwake`, one count of holders). When the app
  leaves the screen the copy goes on in background time; shortly before that runs out it stops, removes
  its unfinished folder and says why (`BackgroundTimeWatch`).
- A movie waits in `tmp/tescam_export` until Files has returned copies of the same sizes and the result
  is closed, or until **Delete Video**. The Export section offers finished and partial movies of an
  earlier launch. Each movie appears with its own manifest, telemetry CSV and GPX where present.
  Before footage opens, **Finished Videos** on the first screen lists them too.
  Starting a scan closes the list so the user can see progress and cancel. Warnings end with the
  launch, so the result says that footage may be missing, or points to the manifest when there is one.
- The plan is worked out again when the app comes back on screen, so space freed in Settings counts.
- The line under **Export video** says in words what blocks the export or what it warns about, and
  otherwise sums up the movie. It opens the whole plan in a sheet, and it stays, dimmed, while a new
  plan is worked out, so the button does not move.
- `TescamTheme` (Utils.swift) keeps the shared tokens: system grouped surfaces, the accent, the
  10pt card radius used by the player card, and spacing. The controls use system button styles.
  The project references sources
  explicitly, so a new `.swift` file will not compile until it is registered in `project.pbxproj`
  for **both** app targets, the way `Utils.swift` is.

## Preview grid

`PreviewPanelCard` shows the grid until one camera is opened with a tap; a second tap or
**All cameras** goes back. The grid comes from `CameraLayoutPlan.build(...)` (Models.swift), the
**same plan the export uses**, so preview matches the exported file:
- HW3 / 4 cameras → **2×2** (front, back / left-repeater, right-repeater).
- HW4 / 6 cameras → **3×2** (front, back, left / right, left-pillar, right-pillar).

Every tile carries its camera's name. On a tile under 200 points wide it is the name alone, small,
with a crossed-out camera when the export leaves that camera out. The names fade out during playback
and return on pause. The camera switches use the same full names; only the dense Mac dock shortens
them.

An opened camera has **Save picture…**. It writes the frame that is on screen as a PNG at its full
recorded size, with the recorded time and the camera in the name, to a place the user chooses. The
paused preview and the saved picture take the frame from the same code, so in a gap nothing is saved.

When another recording has been opened before the frame was read, the picture is dropped without a
panel or an error.

When the system refuses the graphics objects of the preview, which can happen when memory is short, the
picture area says **Preview unavailable** and offers **Try Again**. An export does not depend on it.

The Demo has no footage: its tiles are placeholders, in the same grid, with the same names, and they
open in the same way.

## Export controls + HUD

- Manual export controls are preserved on iOS: the codec picker binds `state.exportPreset`,
  and the **Engrave telemetry** switch binds `exportOverlayOptions.telemetryHUD`
  (default off). `Tescam/NativeExportController.swift` is the current export implementation and
  `docs/architecture/domain-contract.md` owns the shared preset contract.
- **Export HUD flip fix:** the engraved telemetry HUD text rendered upside-down only on iOS.
  The text drawing had an iOS-only branch that flipped the CoreText coordinate system
  (`translateBy(y: canvasHeight)` + `scaleBy(1,-1)`). The pixel-buffer context is already y-up: the
  same space as the panel fill and the macOS AppKit path: so the flip was removed.

- **Results:** a finished movie stays in temporary storage, and every one of this launch has a row in
  the Export section with its recorded time, its size and whether Files has confirmed a copy. A tap
  opens it again to save or share it, a swipe deletes it. A failed export offers **Try Again**, which
  runs the same export once more. A later cancelled share does not undo a
  confirmed copy.
- **Copy Original Clips…** (on both platforms) copies the unchanged files of the selected range, from
  every camera, with the `event.json` beside them, into a new folder at a place the user chooses.
  Every copy is compared with the SHA-256 hash of its recording before it gets its name, no existing
  file is replaced, and files that could not be copied are named.

## Orientation

`Tescam_iPad_Info.plist` holds the orientations (`UISupportedInterfaceOrientations` + `~ipad`):
portrait and both landscape ones, on iPad also upside-down portrait. The target does not generate a
property list, so an `INFOPLIST_KEY_` build setting would have no effect. The iPad window can be
resized; the layout follows its size.

## About and Support

The source menu, the start screen and the iPad Help menu open one sheet with the version and build,
the support address, the website, the privacy notice, the licence texts and the log of the last
export. The log is shown before it can be shared, because it holds file names and recording times.

## Guardrails

- No core edits: the iOS UI binds only to existing `AppState` API.
- Keep the manual codec picker and the engrave-telemetry toggle; don't revert to an automatic-only design.
- Register new Swift files in `project.pbxproj` for both `Tescam` (mac) and `Tescam iPad` targets.
- `TescamTests/IOSWorkspaceSizingTests.swift` checks the choice of arrangement, and
  `tests/test_codebase_invariants.py` checks the folder document types. After a layout change, turn
  the phone and resize the iPad window to check that the controls stay in reach.
