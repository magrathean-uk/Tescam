# Repository, native builds and checks

## Repository map

- `Tescam/`: native app source and resources for macOS and iOS/iPadOS.
- `TescamTests/` and `TescamUITests/`: native test targets.
- `tescam_cli/`: Python CLI package.
- `tests/`: Python unit and integration tests.
- `fixtures/domain/cases/`: shared Swift and Python domain fixtures.
- `script/test_native.sh`: native build and test lane.
- `script/build_and_run.sh`: local macOS build and launch helper.
- `tools/`: local utilities, including the overlay generator.
- `docs/architecture/domain-contract.md`: shared scan, layout, selection, output, and telemetry boundaries.
- `_legacy/`: reference-only material.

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

The `Tescam` and `Tescam iPad` schemes are the maintained app schemes. Keep new Swift files registered for both app targets when they are shared. The iOS/iPadOS UI must continue to bind through the existing `AppState` surface.

## Verification

For an integrated Python change, use the suite from the repository root:

```sh
python3 -m unittest discover tests
```

For an integrated macOS change, use the native unit lane and the source checks. The source checks compare Swift source text, take seconds and need neither Xcode nor FFmpeg; hosted runs apply them to every change:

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
