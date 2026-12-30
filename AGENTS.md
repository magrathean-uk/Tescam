# Tescam

Tescam reads multi-camera dashcam footage. The SwiftUI app for macOS, iPhone and iPad plays the cameras in sync, exports natively and ships through the App Store. The Python CLI plans the same timeline on macOS, Linux and Windows and renders through FFmpeg. The two share rules, not code, so an export test in one path cannot establish behaviour in the other.

## Layout

- `Tescam/`: the app. One engine and two view trees: `Main.swift` starts macOS, `IPadMain.swift` starts iPhone and iPad, `ContentView.swift` forks by platform, and both sides bind to `AppState`. The engine is `Indexer`, `Models`, `PlaybackController`, `MetalRenderer`, `TelemetryProcessor`, `NativeExportController` and `EvidenceFiles`.
- `Tescam.xcodeproj`: the schemes `Tescam` (macOS) and `Tescam iPad` (iPhone and iPad). It lists sources file by file, so a new shared Swift file must be registered in both app targets or one of them does not compile.
- `TescamTests/` and `TescamUITests/`: native tests of the Mac app. `TescamMobileUITests/`: UI tests of the iPhone and iPad app. The three folders pick up new files by themselves. Only the unit tests run in CI.
- `Packages/TescamTelemetry/`: the parser for the telemetry inside the clips. `Packages/magrathean-telemetry/` and `Packages/magrathean-stats/` are copies of packages maintained elsewhere: report a defect in them, do not edit them here, because the next copy would undo it.
- `tescam_cli/` and `tests/`: the CLI and its tests. `tescam-cli`, `tescam.py`, `tescam.sh` and `tescam-cli.bat` all start the same module.
- `docs/architecture/domain-contract.md` and `fixtures/domain/`: the rules both implementations follow, and the cases that pin them.
- `fuzz/`: the fuzzing harness for the telemetry parser, with its seeds and recorded crashes.
- `script/`: generators for synthetic footage, measurement harnesses, build wrappers and the release steps (`release.sh`).
- `marketing/`: App Store screenshots and previews with their sources. `branding/`: the icon master.

## Commands

Run them from the repository root.

- Run the CLI: `./tescam-cli /path/to/clips --dry-run` prints the plan without rendering. Both planning and rendering need `ffmpeg` and `ffprobe` on `PATH`.
- Shared rules, in seconds: `python3 -m unittest tests.test_domain_contract`. Frame rate, the end of a camera and picture size and colour have their own modules: `tests.test_frame_rate`, `tests.test_export_endpoints` and `tests.test_orientation_colour` (these render, so they need FFmpeg).
- After any change to Swift source, a property list or the project file: `python3 -m unittest tests.test_codebase_invariants`. It reads the source as text, takes seconds, needs neither Xcode nor FFmpeg, and hosted runs apply it to every change.
- One Python module: `python3 -m unittest tests.test_scanner`
- The whole Python suite: `python3 -m unittest discover tests`. Tests that need FFmpeg are skipped without it, so read the skip count before you call it a pass, or set `TESCAM_REQUIRE_FFMPEG=1` to make a missing FFmpeg fail.
- Native tests: `TESCAM_NO_SIGNING=1 script/test_native.sh`, with the same build settings as CI. Name a suite or a test for a small change, for example `script/test_native.sh TescamTests/TrimAlignmentTests`.
- The telemetry parser alone, on macOS or Linux: `swift test --package-path Packages/TescamTelemetry`.
- iPhone and iPad, compile only: `xcodebuild -project Tescam.xcodeproj -scheme 'Tescam iPad' -derivedDataPath build -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build`. CI only compiles this target.
- iPhone and iPad export controls, on a phone and a tablet simulator: `TESCAM_NO_SIGNING=1 script/test_native.sh TescamMobileUITests`. CI does not run them.
- After a change to the shared rules: `PYTHONPATH=. python3 script/regen_fixtures.py` shows what differs from the fixtures. Check it against the contract, then store it with `--write`. Without the path the script stops on a clean checkout, or uses an installed copy of the package instead of this one.
- There is no linter or formatter. `git diff --check origin/main...HEAD` checks committed work for whitespace errors and `git diff --cached --check` staged work; plain `git diff --check` sees only unstaged edits.

Do not run `script/build_and_run.sh` while someone is using the app: it stops every running copy first.

## Small changes

- For `tescam_cli/`, run the matching `tests/test_*.py` module. For a shared rule, run `tests.test_domain_contract` and `TescamTests/DomainFixtureParityTests` as well.
- For `Tescam/`, start with `ScanCoverageTests` for indexing, `TrimAlignmentTests` for selection, `PreviewFrameTimingTests` for playback, `ExportedMovieTests` for rendering or `EvidenceFilesTests` for evidence. Run the package tests for `Packages/TescamTelemetry/`.
- A change of wording, colour or layout, or a tidy-up without a change in behaviour, gets no new test.

## What must stay true

- Source recordings are never written, renamed or deleted, because they can be the only evidence of an incident.
- The app and the CLI give the same plan for the same files. A change to scanning, grouping, layout, selection, frame rate or output names updates the contract, the fixtures, the Swift side and the Python side together.
- Every picture belongs to its moment. A camera that ends early holds its last frame for 0.25 s and then turns black, a missing camera is black from the start, the other cameras keep playing and the movie keeps its length. A frozen or shifted camera would misstate what happened.
- The preview and the export use the same layout plan, so what people see is what they get.
- An unfinished export never looks finished. Publish the movie only when it is complete, and the evidence manifest after everything it describes.
- Telemetry carries its status. A missing value stays missing and is never shown as zero; a stale or estimated one says so.
- Clips are untrusted input. Check every size and offset read from a file, and return an error instead of trapping.
- Location leaves the app only when the user asks for it: the engraved telemetry and the evidence files stay off by default. System logs and usage events carry no path, file name, time of recording or position; the export log, which does, stays on the device unless the user shares it.
- The app keeps the manual codec choice and the telemetry switch.
- Everything shipped must be compatible with GPL-3.0-only. Keep licences with the resources they cover. Use no other company's marks in names, subtitles or promotional text.

## Test data

Use generated clips with known timestamps. `python3 script/make_incident_sample.py <new folder outside the checkout>` draws two events, the second with a missing camera (it needs FFmpeg with `libx264`). Never commit, display or record personal footage, places or identifiers.

## Needs separate approval

Building and testing do not authorise any of these; ask first and name the action:

- signing (`script/release.sh archive` does), uploading or submitting a build, and any change in App Store Connect;
- tags, GitHub releases, merges to `main` and symbol uploads;
- a change to entitlements, the privacy manifest, network behaviour or what usage events carry, because the published privacy statements depend on them.

## Where decisions and state live

- Version and build number: the Xcode project. Released changes: `CHANGELOG.md`.
- Release record: `docs/development/current-asc-platform-version.md`. It is a snapshot, not a live App Store query. Release steps and what to do when a version is bad: `docs/development/runbook.md`.
- Behaviour shared by both implementations: the domain contract. Evidence file format: `docs/architecture/evidence-files.md`. Mobile layout: `docs/architecture/ios-ipados-app.md`.
- Open work: GitHub issues.

## Done means

- The smallest check that covers the change has run, and you say what ran, where, and what was skipped.
- For an export change you opened the actual result on the affected platform and recorded its duration, camera layout, expected gaps and any rendering check you skipped.
- For a missing camera, a gap or an interrupted export you checked both the timeline alignment and what is left at the destination.
- For an interface change you made one targeted interaction check on the affected platform.
- The documents that describe the behaviour changed with it.
- The change holds source only: no build products, footage, review evidence or store operations.
