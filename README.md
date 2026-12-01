<p align="center">
  <img src="Tescam/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="96" height="96" alt="">
</p>

<h1 align="center">Tescam</h1>

<p align="center">A multi-camera dashcam footage browser and exporter for macOS, iPhone and iPad, with a portable Python CLI.</p>

<p align="center">
  <a href="https://apps.apple.com/gb/app/tescam/id6787877132">Get Tescam on the App Store</a> ·
  <a href="https://magrathean.uk/solutions/tescam/">Website</a> ·
  <a href="docs/index.md">Documentation</a> ·
  <a href="https://magrathean.uk/solutions/tescam/privacy/">Privacy</a>
</p>

## Overview

Tescam is maintained by Magrathean. The native SwiftUI app and the Python CLI both read
dashcam clip trees, resolve camera names and duplicate clips, and plan a selected time
range for export. The app is the shipping macOS, iPhone and iPad export path and adds
synchronised playback. The CLI is a portable FFmpeg workflow for macOS, Linux and Windows.
Get the app for iPhone, iPad or Mac from the App Store. To use the CLI, clone or download
this repository and follow the quick start below.

## Features

- Native SwiftUI app targets for macOS and iOS/iPadOS, sharing the indexing, playback, telemetry, layout, and native export engine.
- macOS review workspace plus an adaptive iPhone and iPad interface.
- Tesla legacy four-camera and HW4 six-camera layouts. Automatic selection uses the available camera names; missing cameras remain visible as black placeholders.
- Timeline playback, trim range selection, duplicate resolution, codec selection, and native export. The app can engrave timestamp, speed, Autopilot, pedal/brake, steering, heading, and route overlays when telemetry is available.
- Optional evidence files with each export: a manifest with SHA-256 hashes of the output and source clips, a telemetry CSV, and a GPX track ([details](docs/architecture/evidence-files.md)).
- Python CLI modes for evidence HEVC, lossless HEVC, review, and share output, plus event listing, event-centered export, dry runs, JSON manifests, output conflict policies, and explicit ffmpeg/ffprobe paths.

The current Xcode targets use native export and do not include FFmpeg in their resource build phases. Native Original passthrough and telemetry engraving are app features. The CLI does not inspect SEI telemetry metadata and does not apply native camera-track cuts.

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

## Requirements

For the CLI, use Python 3.9 or newer, plus `ffmpeg` and `ffprobe` installed separately (the repository does not ship them) and on `PATH`, or passed with `--ffmpeg`/`--ffprobe` or the `TESCAM_FFMPEG`/`TESCAM_FFPROBE` environment variables. The CLI test suite and package build are verified with Python 3.14.7. Evidence and lossless HEVC modes require an ffmpeg build with `libx265`.

For the native app, use Xcode on macOS. The current project targets macOS 26 and iOS/iPadOS 26. The Xcode project is the version and build source of truth. The version and build numbers are declared there, not in this file.

## CLI quick start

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

`--profile` accepts `auto`, `legacy4`, or `sixcam`. `--duplicate-policy` accepts `merge-by-time`, `prefer-newest`, or `keep-all`. `--dry-run` prints the resolved plan without rendering. `--dry-run-json PATH` writes the schema version 1 manifest to a fresh file, or to standard output when `PATH` is `-`.

Use a separate output directory for exports. With `--output-conflict`, `unique` takes the next available numbered name at publication and `error` leaves an occupied name in place. `overwrite` replaces an unrelated destination after a successful encode. The CLI refuses destinations that point to source recordings.

The default CLI mode is `evidence-hevc`, which uses x265 CRF 6 when the selected ffmpeg encoder supports it. The other modes are `lossless`, `quality`, `review`, and `share`. The CLI normalizes a non-`.mp4` output path to `.mp4` and appends a numeric suffix under the default `unique` conflict policy.

## Native app development

Use the repository scripts to load the configured build environment and derived-data destination:

```sh
script/test_native.sh
script/build_and_run.sh
```

The native test script uses `TESCAM_BUILD_ENV` when set. Otherwise it checks for `build-env.sh` in `BOLYKI_SOURCE_ROOT` (default `~/dev/source`), then `~/dev/machine/bin`. It needs a compatible environment and a routed DerivedData path. It runs `TescamTests` by default. Pass a single Xcode test selector to run a focused unit or UI test.

The `Tescam` and `Tescam iPad` schemes are the maintained app schemes. Keep new Swift files registered for both app targets when they are shared. The iOS/iPadOS UI must continue to bind through the existing `AppState` surface.

## Verification

For an integrated Python change, use the suite from the repository root:

```sh
python3 -m unittest discover tests
```

For an integrated macOS change, use the native unit lane:

```sh
script/test_native.sh
```

For whitespace-only hygiene:

```sh
git diff --check
```

Use an existing targeted check for a small fix and reuse passing CI or local checks that cover the same code and platform. Shared domain changes must keep the [domain contract](docs/architecture/domain-contract.md), `fixtures/domain/cases/`, the Python tests, and native parity tests aligned. [Verification runbook](docs/development/runbook.md#validation)

## Documentation

- [Documentation index](docs/index.md)
- [Runbook](docs/development/runbook.md): setup, CLI options, native commands, debug flow, and release checks.
- [Domain contract](docs/architecture/domain-contract.md): shared camera, duplicate, layout, output, and telemetry behavior.
- [iOS and iPadOS architecture](docs/architecture/ios-ipados-app.md): entry points, adaptive layout, safe areas, and export controls.
- [Support](.github/SUPPORT.md) and [contribution guidance](.github/CONTRIBUTING.md).
- [Recorded App Store metadata](docs/development/current-asc-platform-version.md), a repository snapshot.
- [Security policy](.github/SECURITY.md): reporting route, scope, and safe-harbor terms.

## Licence

Tescam is free software under the [GNU General Public License, version 3](LICENSE)
(GPL-3.0-only). Copyright © 2026 MAGRATHEAN UK LTD. You may use, study, change and share it
on the terms of that licence. [NOTICE](NOTICE) records the FFmpeg build that earlier revisions shipped and where its
source is; the full third-party inventory is in
[docs/legal/third-party-notices.md](docs/legal/third-party-notices.md). The licence covers the
code, not the Tescam name or icon: see [docs/legal/trademarks.md](docs/legal/trademarks.md).
App Store distribution and your responsibility for recordings are in
[docs/legal/overview.md](docs/legal/overview.md). Contributions: see
[CONTRIBUTING](.github/CONTRIBUTING.md). Tescam is independent. It is not affiliated with,
endorsed by or supported by Tesla, Inc.

Questions: [contact@magrathean.uk](mailto:contact@magrathean.uk). Security reports: [.github/SECURITY.md](.github/SECURITY.md).

<sub>© 2026 MAGRATHEAN UK LTD · GPL-3.0-only · <a href="https://github.com/magrathean-uk/.github/blob/main/LEGAL.md">Legal</a></sub>
