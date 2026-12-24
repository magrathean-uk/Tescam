# Tescam — Current App Store Connect Release

## 2027.1.1 (build 15), submitted 19 December 2026

- 2027.1.0 build 13 was approved with a manual release and released on both platforms on 19 December 2026 at about 22:45 GMT. Read back `READY_FOR_SALE`.
- Build 14 (2027.1.0) was uploaded first but could not be attached: the API does not change the build of a version pending developer release. It is unused.
- 2027.1.1 carries the fixes for issues #11 to #41, archived from `6f43f6c` with Xcode 27.3 and uploaded with `asc builds upload`. Release type `AFTER_APPROVAL`, no phased release recorded. Metadata copied from 2027.1.0; What's New (en-GB) set on both platforms.
- Read back 19 December 2026 22:54 GMT: both versions `WAITING_FOR_REVIEW`, both builds `VALID`.
- Crash symbols for build 15, with sources, were uploaded for both platforms on 20 December 2026 with `script/upload-dsyms.sh`. The upload interface of the crash server is not open to the public internet; maintainers keep the access procedure and the token outside this repository.

The identifiers of versions, builds, localisations and review submissions are not kept here. Read them from App Store Connect before each change, with the commands under [Build and metadata checks](#build-and-metadata-checks).

## Earlier record (1.1)

App Store Connect readback on 1 December 2026 confirmed Tescam 1.1, build 9, was available on iOS, iPadOS and macOS.

## Release summary

Tescam 1.1 adds Evidence files: an export option that writes, next to each export, a manifest with
SHA-256 fingerprints of the source clips and the exported video, plus telemetry as CSV and GPX when the
recording has it. Shipped directly to App Store Connect with no TestFlight. Store
assets carry forward from 1.0 and are under `marketing/screenshots/asc_out/` (five iPhone, five iPad,
four Mac screenshots).

## Live release records

- App: `Tescam`; App Store app ID `6787877132`
- Bundle ID, both platforms: `com.magrathean.teslacam`
- Version `1.1`, build `9`, archived from the commit tagged `v1.1.0`
- Copyright: `2026 MAGRATHEAN UK LTD`
- Release mode: `AFTER_APPROVAL` (automatic)
- Export compliance: `usesNonExemptEncryption = false` on both builds (set with `asc builds update`)
- Submitted 26 November 2026 at 07:31 GMT (iOS) and 07:32 GMT (macOS).
- Read back on 1 December 2026. Both platforms reported `READY_FOR_DISTRIBUTION` (also rendered as `READY_FOR_SALE`) with build 9 `VALID`.

macOS: the pending 1.0.1 review submission was withdrawn, the same version's string was changed to
`1.1`, build 9 attached and resubmitted. The 1.0.1 macOS build 8 was never released.

### Shared App Info

- Name `Tescam`; subtitle `Local dashcam video editor`
- Age-rating declaration unchanged from 1.0

## Signing and upload

`script/release.sh archive` archives and exports both apps, see [Releases](runbook.md#releases). It signs
automatically with the team of the Xcode project and `script/ExportOptions.plist`. Until 1.1 the
packages were uploaded with `xcrun altool --upload-app`, from 2027.1.1 with `asc builds upload`. The
macOS archive and export run under `umask 022`: with `umask 077` the pkg holds root-only files and App
Store Connect rejects it (error 90255). Signing material and API keys stay outside the repository.

## Live URLs

- Marketing: `https://magrathean.uk/solutions/tescam/`
- Support: `https://magrathean.uk/solutions/tescam/` (no `/support/` page exists; it returns 404)
- Privacy policy: `https://magrathean.uk/solutions/tescam/privacy/` (shared App Info localization)
- Terms: `https://magrathean.uk/solutions/tescam/terms/`
- Review contact: `contact+tescam@magrathean.uk`
- What's New (1.1): `New: Evidence files. Turn it on in export options to save, next to each export, a manifest with SHA-256 fingerprints of the source clips and the exported video, plus the telemetry as CSV and GPX when the recording has it. Useful when you hand footage to an insurer or the police.`

## Store copy

### iPhone and iPad

Promotional text:

```text
Review multi-camera dashcam footage, trim the useful range and export evidence clips locally on iPhone and iPad.
```

Description:

```text
Tescam is a local viewer and exporter for multi-camera car dashcam recordings on iPhone and iPad. Choose a recordings folder, review up to six synchronised camera angles on one timeline, trim the useful range, pick the cameras you need, and export clear evidence clips in H.265 (HEVC) or H.264.

Built for local review: timeline scrubbing, synchronised playback, camera selection, precise export ranges, duplicate-aware scanning, and optional telemetry engraving when the recording contains it. Optional evidence files add SHA-256 fingerprints and telemetry CSV/GPX to each export.

Tescam processes only the recordings you select, on your device. It does not sign in to any account, connect to or control a vehicle, or upload footage. You stay responsible for collecting, retaining and sharing footage lawfully.

Tescam is an independent app by MAGRATHEAN UK LTD and is not affiliated with or endorsed by any vehicle manufacturer.

Terms of use: https://magrathean.uk/solutions/tescam/terms/
```

### Mac

Promotional text:

```text
Review multi-camera dashcam footage, trim the useful range and export evidence clips locally on your Mac.
```

Description:

```text
Tescam is a local viewer and exporter for multi-camera car dashcam recordings on Mac. Choose a recordings folder, review up to six synchronised camera angles on one timeline, trim the useful range, pick the cameras you need, and export clear evidence clips in H.265 (HEVC) or H.264.

Built for local review: timeline scrubbing, synchronised playback, camera selection, precise export ranges, duplicate-aware scanning, and optional telemetry engraving when the recording contains it. Optional evidence files add SHA-256 fingerprints and telemetry CSV/GPX to each export.

Tescam processes only the recordings you select, on your Mac. It does not sign in to any account, connect to or control a vehicle, or upload footage. You stay responsible for collecting, retaining and sharing footage lawfully.

Tescam is an independent app by MAGRATHEAN UK LTD and is not affiliated with or endorsed by any vehicle manufacturer.

Terms of use: https://magrathean.uk/solutions/tescam/terms/
```

Keywords on both platforms:

```text
dash cam,car camera,driving recorder,export,evidence,hevc,h264,timeline,multi camera,trim,clips
```

## Texts for the next version

These texts are approved and not published yet. Remove this section once they are.

### Store description, both platforms

Under REVIEW EVERY ANGLE:

```text
• Open a saved event from a searchable list with its time, place and reason, when the car recorded them.
• Play from quarter speed to 4×, or expand a single camera.
```

After WHAT IT READS:

```text
• No recordings to hand? Look around with the built-in Demo.
```

### What's New, and the privacy section of the description

iPhone and iPad, in both places:

```text
Since version 2027.1.0 Tescam sends anonymous usage counts and crash reports to Magrathean's own servers. They never contain footage, file names, places or recording times.
```

Mac versions up to 2027.1.1 had no network access and sent nothing, so the Mac wording differs. What's New:

```text
From this version Tescam sends anonymous usage counts and crash reports to Magrathean's own servers. They never contain footage, file names, places or recording times.
```

Privacy section of the Mac description:

```text
Tescam sends anonymous usage counts and crash reports to Magrathean's own servers. They never contain footage, file names, places or recording times.
```

### Privacy notice

The notice is published on the website, not from this repository. Publish both additions before the version is released.

In the list of usage data:

```text
whether evidence files were off, written, cancelled or failed
```

In the section on stored data:

```text
Tescam keeps the log of the last export on your device. It holds file names, cameras and recording times, and is replaced by the next export. While an export runs, Tescam also keeps a note of its folder, so that it can clean up after a crash. A cache of clip lengths and picture sizes holds no names, places or times. On iPhone and iPad the app remembers the range, position, cameras and codec of the last session until you choose another folder. Exported videos carry the time of recording as their creation date.
```

## Screenshots

From 2027.1.0 the sets come from the iOS 27 design and are built with the shared `asc-screens`
tool: `marketing/screenshots/asc-screens.json` frames the raw captures in `marketing/screenshots/raw/`
with the caption copy in `marketing/screenshots/copy.json` into `marketing/screenshots/asc_out/en-GB/`
(five iPhone 6.9", five iPad 13" and five Mac images). They are not uploaded yet. The
images for scenes 03 and 05 still carry earlier captions than `copy.json`: retake the captures and
frame them again before an upload. The 1.1 record below describes the set that is live now.

The 1.1 upload assets were under `marketing/screenshots/asc_out/` and
contain five distinct images for each mobile family and four for Mac. The iPhone
set was regenerated on 1 October 2026 so that its first caption names no brand:

- iPhone: `marketing/screenshots/asc_out/iphone/`, `APP_IPHONE_67`, 1320 × 2868
- iPad: `marketing/screenshots/asc_out/ipad/`, `APP_IPAD_PRO_3GEN_129`, 2064 × 2752
- Mac: `marketing/screenshots/asc_out/mac/`, `APP_DESKTOP`, 2880 × 1800

The 14 uploaded assets passed `asc screenshots validate` with zero errors and
zero warnings. Their upload state was `COMPLETE` when this handoff was
refreshed. A fifth Mac capture was retained locally but not uploaded because
its decoded pixels duplicated another Mac screenshot.

## Build and metadata checks

```sh
APP_ID=6787877132
VERSION=2027.1.1
BUILD=15

asc builds list --app "$APP_ID" --version "$VERSION" --build-number "$BUILD" --processing-state all
asc review submissions-list --app "$APP_ID"
# With the version identifier of each platform:
asc versions view --version-id "$VERSION_ID" --include-build --include-submission
asc localizations list --version "$VERSION_ID" --include appScreenshotSets
```

Both 1.1 versions cleared review and were available for distribution at the
1 December readback. The 1.1 submission validation reported zero blocking
errors and flagged keywords and App Privacy publication for follow-up. App
Privacy publication remains a manual check because the public API does not
expose its publish state. Follow the current candidate receipt and release
authority for any future submission.
