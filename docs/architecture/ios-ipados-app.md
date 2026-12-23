# iOS / iPadOS App

Goal: ship a proper portrait-first iPhone + iPad app from the **same core** as the
macOS app, with a native touch UI, correct Dynamic Island / safe-area handling, and
the Teslatlas visual language: no changes to the shared engine.

Read first:
- `Tescam/ContentView.swift`: the whole cross-platform view tree.
- `Tescam/Utils.swift`: `TescamTheme` design tokens + `TescamSceneBackground`.
- `Tescam/IPadMain.swift`: the iOS `@main` scene.
- `Tescam/Main.swift`: the macOS AppKit entry (unchanged).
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
single adaptive **`IOSWorkspace`**. `isWide = proxy.size.width > proxy.size.height` picks:

- **`compactBody` (portrait / narrow)**: the system navigation bar carries the title and a
  cameras · duration subtitle. Below it the player card (aspect-sized) and the transport row stay
  put, and a grouped `Form` scrolls under them: Timeline → Export range → Cameras → Export.
  The **Export video** button sits in a system bottom bar above the home indicator via
  `.safeAreaBar(edge: .bottom)`, so the form scrolls under it with the scroll edge effect.
- **`wideBody` (landscape / iPad)**: an `HStack`: a **filling player** on the left (all cameras,
  biggest possible) and a **control column** on the right (transport pinned at the top, the same
  grouped `Form` below, Export in the column's bottom bar). The navigation bar is hidden here so
  the footage grid keeps the whole height.

The old landscape-only dock (`IOSReviewWorkspace` / `IOSControlDock` / `IOSWorkspaceMetrics` /
`IOSClipSummaryBar` / `IOSClipDetailsSheet`) and the `IPadLandscapeLockScreen` "Rotate Device"
screen were **deleted**. Do not reintroduce a horizontally-scrolling control row: it pushed the
Export button off-screen and left dead space.

## Safe area / Dynamic Island

- `IOSContentView` is `GeometryReader { … }.background(TescamSceneBackground())` with **no**
  `ignoresSafeArea` on the reader. `proxy.size` is therefore already the usable, island-free size;
  hand it straight to the workspace. The scene background bleeds under the Island via its **own**
  `ignoresSafeArea`.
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
  left to the bars, sheets and the floating Export button (`.glassProminent` in the bottom bar),
  as the HIG asks.
- Empty and loading states use `ContentUnavailableView` and `ProgressView`. Labels over the
  footage use `.regularMaterial`.
- Export progress and its result are one system sheet (`exportStatusSheet`) on both platforms. It
  cannot be swiped away; its own Cancel / Done / Share (iOS) or Reveal File (macOS) buttons close it.
- `TescamTheme` (Utils.swift) keeps the shared tokens: system grouped surfaces, the accent, the
  10pt card radius used by the player card, and spacing. There are no custom `ButtonStyle`s;
  `tests/test_codebase_invariants.py` keeps it that way. The project references sources
  explicitly, so a new `.swift` file will not compile until it is registered in `project.pbxproj`
  for **both** app targets, the way `Utils.swift` is.

## Preview grid

`PreviewPanelCard` always uses `previewLayoutMode = .grid`; the arrangement comes from
`CameraLayoutPlan.build(...)` (Models.swift), the **same plan the export uses**, so preview matches
the exported file:
- HW3 / 4 cameras → **2×2** (front, back / left-repeater, right-repeater).
- HW4 / 6 cameras → **3×2** (front, back, left / right, left-pillar, right-pillar).

The demo placeholder (no footage) mirrors this: `columns = count > 4 ? 3 : 2`.

## Export controls + HUD

- Manual export controls are preserved on iOS: the codec picker binds `state.exportPreset`
  (`setExportPreset`), and the **Engrave telemetry** switch binds `exportOverlayOptions.telemetryHUD`
  (default off). `Tescam/NativeExportController.swift` is the current export implementation and
  `docs/architecture/domain-contract.md` owns the shared preset contract.
- **Export HUD flip fix:** the engraved telemetry HUD text rendered upside-down only on iOS.
  `ExportOverlayDrawing.drawText` had an iOS-only branch that flipped the CoreText coordinate system
  (`translateBy(y: canvasHeight)` + `scaleBy(1,-1)`). The pixel-buffer context is already y-up: the
  same space as the panel fill and the macOS AppKit path: so the flip was removed. (Known minor gap:
  `drawSymbol` still has no iOS branch, so HUD icons are absent on iOS export.)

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
- `tests/test_codebase_invariants.py` pins the iOS layout facts (single adaptive `IOSWorkspace`,
  split-column wide layout, portrait-first orientation, 2×2 preview, safe-area discipline, upright
  HUD). Update those invariants in the same change when the layout legitimately changes.
