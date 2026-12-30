# Repository, native builds and checks

## Repository map

- `Tescam/`: native app source and resources for macOS and iOS/iPadOS.
- `TescamTests/` and `TescamUITests/`: native test targets for the Mac app.
- `TescamMobileUITests/`: UI tests of the iPhone and iPad app, on the sample timeline.
- `tescam_cli/`: Python CLI package.
- `tests/`: Python unit and integration tests.
- `fixtures/domain/cases/`: shared Swift and Python domain fixtures.
- `script/test_native.sh`: native build and test lane.
- `script/build_and_run.sh`: local macOS build and launch helper.
- `script/measure_*`: harnesses that measure the real code on synthetic clips.
- `docs/architecture/domain-contract.md`: shared scan, layout, selection, output, and telemetry boundaries.
- `branding/tescam-logo.svg`: the master of the app icon. The icon that ships, in `Tescam/Assets.xcassets/AppIcon.appiconset/`, is this drawing on an opaque background (`#080B12`). `branding/AppIcon-source.png` is an earlier construction sketch and does not match it.

## Native app requirements

Use Xcode on macOS. The current project targets macOS 26 and iOS/iPadOS 26. The Xcode
project is the version and build source of truth. The version and build numbers are declared
there, not in the README.

## Native app development

A clean checkout needs no other setup:

```sh
TESCAM_NO_SIGNING=1 script/test_native.sh
TESCAM_NO_SIGNING=1 script/build_and_run.sh
```

The test script runs `TescamTests` by default. Pass a single Xcode test selector to run a focused unit or UI test. The run script stops a running Tescam first. For signing, a build environment file and the build location, see the [runbook](development/runbook.md#native-app).

The `Tescam` and `Tescam iPad` schemes are the maintained app schemes. The project lists app sources one by one: add a new shared Swift file in Xcode to both app targets (File inspector, Target Membership), or one of the apps does not compile. New files in `TescamTests/`, `TescamUITests/` and `TescamMobileUITests/` are picked up by themselves. The iOS/iPadOS UI must continue to bind through the existing `AppState` surface.

## Verification

For an integrated Python change, use the suite from the repository root:

```sh
python3 -m unittest discover tests
```

For an integrated macOS change, use the native unit lane and the source checks. The source checks look for forbidden calls and required settings in the source text, take seconds and need neither Xcode nor FFmpeg; hosted runs apply them to every change:

```sh
TESCAM_NO_SIGNING=1 script/test_native.sh
python3 -m unittest tests.test_codebase_invariants
```

For whitespace-only hygiene:

```sh
git diff --check                      # unstaged edits
git diff --cached --check             # staged work
git diff --check origin/main...HEAD   # commits
```

Use an existing targeted check for a small fix and reuse passing CI or local checks that cover the same code and platform. Shared domain changes must keep the [domain contract](architecture/domain-contract.md), `fixtures/domain/cases/`, the Python tests, and native parity tests aligned. [Verification runbook](development/runbook.md#validation)
