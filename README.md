<p align="center">
  <img src=".github/icon.png" width="96" height="96" alt="">
</p>

<h1 align="center">Tescam</h1>

<p align="center">Browse, play back and export multi-camera dashcam footage on Mac, iPhone and iPad, or from a portable command line.</p>

<p align="center">
  <a href="https://apps.apple.com/gb/app/tescam/id6787877132">App Store</a> ·
  <a href="https://magrathean.uk/solutions/tescam/">Website</a> ·
  <a href="https://github.com/magrathean-uk/Tescam/tree/main/docs">Documentation</a> ·
  <a href="https://magrathean.uk/solutions/tescam/privacy/">Privacy</a>
</p>

- Native **SwiftUI** app for macOS, iPhone and iPad with synchronised playback and native export.
- A **Python** CLI runs the same planning on macOS, Linux and Windows, rendering through FFmpeg.
- Reads dashcam clip trees from local folders and writes exports to a destination you choose.

## Documentation

The [documentation index](docs/index.md) links the runbook, the shared
[domain contract](docs/architecture/domain-contract.md), the iOS and iPadOS architecture
and the legal notes. The [CLI guide](docs/cli.md) has requirements and options;
[repository, native builds and checks](docs/repository.md) covers the source map and test
lanes. Rules for contributors are in [AGENTS.md](AGENTS.md); see also
[contributing](.github/CONTRIBUTING.md) and [support](.github/SUPPORT.md).

Getting started with the CLI needs Python 3.11 or newer. Planning and rendering also need
`ffmpeg` and `ffprobe` on `PATH`; listing events does not. From the repository root:

```sh
./tescam-cli
./tescam-cli /path/to/Tescam --list-events
./tescam-cli /path/to/Tescam --event 1 --pre 30 --post 30 -o ~/event.mp4
```

For the app, install it from the App Store, or open `Tescam.xcodeproj` in Xcode and run
`script/build_and_run.sh`.

## Features

- Adaptive review workspace on macOS and a touch interface on iPhone and iPad.
- Tesla legacy four-camera and HW4 six-camera layouts; missing cameras show as black placeholders.
- Encrypted recordings (the `EncryptedClips` folder of newer cars) cannot be opened. The app and the CLI say how many there are and
  what to do: decrypt them at [dashcam.tesla.com](https://dashcam.tesla.com), or switch off Controls > Safety > Encrypt Dashcam
  Recordings in the car for future recordings. Whether the clips that site returns open here has not been tested yet.
- Timeline playback, trim range selection, duplicate resolution and codec selection.
- Native export with an optional overlay of timestamp, speed, Autopilot, pedal, steering, heading and position when telemetry is present.
- Copies of the original clips of a range, each checked against its SHA-256 hash, and full-size pictures of a single camera.
- Optional evidence files with each export: a manifest with SHA-256 hashes and, if you choose, a telemetry CSV and a GPX track ([details](docs/architecture/evidence-files.md)).
- CLI modes for evidence HEVC, lossless HEVC, review and share output, with event listing, event-centred export, dry runs and JSON manifests.
- The app sends anonymous usage counts and crash reports to Magrathean's own servers, never footage; see [Privacy](https://magrathean.uk/solutions/tescam/privacy/).

## Screenshots

<p>
  <img src="marketing/screenshots/asc_out/en-GB/mac/01-overview.png" width="400" alt="Overview on Mac">
  <img src="marketing/screenshots/asc_out/en-GB/mac/02-playback.png" width="400" alt="Playback on Mac">
</p>
<p>
  <img src="marketing/screenshots/asc_out/en-GB/iphone/05-export.png" width="160" alt="Export on iPhone">
</p>

More are in [marketing/screenshots](marketing/screenshots/asc_out/en-GB).

## Security

Report vulnerabilities privately; see [SECURITY.md](.github/SECURITY.md).

## Licence

[GPL-3.0-only](LICENSE), copyright 2026 Magrathean UK Ltd, with an
[additional permission under section 7](LICENSE-EXCEPTION) to link sentry-cocoa, including its Apple Public
Source License 2.0 parts, for crash reports. [NOTICE](NOTICE) records the
FFmpeg build that earlier revisions shipped; the full inventory is in
[third-party notices](docs/legal/third-party-notices.md). The licence covers the code, not
the Tescam name or icon: see [trademarks](docs/legal/trademarks.md). Distribution and
responsibility for recordings are in the [legal overview](docs/legal/overview.md).
Tescam is independent and is not affiliated with, endorsed by or supported by Tesla, Inc.

## Credits

Built by [Magrathean UK](https://magrathean.uk); questions to
[contact@magrathean.uk](mailto:contact@magrathean.uk). Video rendering in the CLI uses
[FFmpeg](https://ffmpeg.org).
