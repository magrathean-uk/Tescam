# Changelog

Tescam for iPhone, iPad and Mac. Versions follow calendar versioning (year.month.patch) from 2026.12.0.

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
