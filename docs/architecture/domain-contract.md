# Tescam Domain Contract

This contract pins the behavior that must stay aligned between the native macOS app and the Python CLI. The app remains the shipping macOS export path. The CLI remains portable and dependency-light.

## Camera vocabulary

The canonical camera values, in canonical render order, are:

```text
front, back, left_repeater, right_repeater, left, right, left_pillar, right_pillar
```

Camera tokens parsed from filenames are lowercased, hyphens converted to underscores, repeated underscores collapsed, and trailing numeric suffixes removed. After normalization, accepted aliases are: `fwd` / `forward` → `front`; `rear` / `rear_camera` → `back`; `left_rear` → `left_repeater`; `right_rear` → `right_repeater`. Tokens containing both a side word and `pillar` map to the pillar camera on that side; tokens containing both a side word and `repeat` map to the repeater on that side. Tokens that do not normalize to one of the canonical values are ignored.

## Clip file discovery

Source inputs are treated as untrusted media trees. Recursive scans consider regular `.mp4` and `.mov` files whose basename matches:

```text
YYYY-MM-DD_HH-MM-SS-CAMERA.(mp4|mov)
```

The timestamp is parsed with `yyyy-MM-dd_HH-mm-ss` / `%Y-%m-%d_%H-%M-%S` in the local timezone used by the process. The `CAMERA` token is normalized using the rules in **Camera vocabulary** above. Files with malformed timestamps, unknown camera tokens, unsupported extensions, or hidden path components are ignored. Hidden path components are any relative path segment beginning with `.`.

## Duplicate policy

A duplicate file is a file with the same timestamp and normalized camera as another indexed file.

`merge-by-time` / `mergeByTime` produces one clip set per timestamp and keeps the lexicographically earliest path for duplicate timestamp-camera pairs.

`prefer-newest` / `preferNewest` produces one clip set per timestamp and keeps the file with the greatest modification time for duplicate timestamp-camera pairs. Modification-time ties fall back to the lexicographically earliest path.

`keep-all` / `keepAll` keeps the first timestamp set as the primary set. If a later file has a camera that is missing from the primary set, it is added to the primary set. If a later file duplicates an existing timestamp-camera pair, it creates an additional one-camera clip set for that duplicate file.

Duplicate timestamp count is the number of timestamps with at least one duplicate timestamp-camera pair, not the number of duplicate files.

## Clip grouping and sort order

Clip sets are sorted by start time, then timestamp string, then deterministic file paths. A clip set duration is the maximum duration among its readable cameras: a clip whose length cannot be read does not lengthen the set. When no camera has a length, both the app and the CLI assume 60 s. The CLI scan manifest does not probe durations.

## Layout selection

Layouts use the canonical camera order from **Camera vocabulary**. The three profiles are:

`legacy4` / forced 4-camera uses `front, back, left_repeater, right_repeater` in a two-by-two layout.

`sixcam` / forced 6-camera uses `front, back, left side, right side, left_pillar, right_pillar` in a two-by-three layout, filled row by row. Six-camera cars write `left_repeater` and `right_repeater`, so these are the side cameras. Where the footage has `left` or `right` and not the repeater of that side, as in some older folders, that camera takes the side cell. With neither, the side cell belongs to the repeater, or to `left`/`right` when only the other one of the pair was recorded.

`auto` chooses the 6-camera layout when `left_pillar` or `right_pillar` is present, or when `left` or `right` is present without the repeater of its side. Otherwise it chooses the 4-camera layout.

"Present" means a file in at least one of the **selected** clip sets, not anywhere in the source: a four-camera range of a library that also holds six-camera recordings gets the 4-camera layout with both repeaters. Cameras that are switched off in the app still count, so the grid does not change with the switches. The app decides the layout once, in `CameraLayoutPlan`; the movie, the export plan, the camera switches and the preview all follow it.

Layout plans expose a requested profile, expected cameras, render order, hidden cameras, canvas size, and cell rectangles. Missing expected cameras render as black placeholders. Present cameras outside the selected profile are listed as hidden cameras instead of silently changing the grid. When a selection has both `left` and `left_repeater`, the repeater is shown and `left` is recorded as hidden; the right side follows the same rule.

Cell sizes come from the largest width and height of each camera over all selected clips. A clip that cannot be read has no size; without any size a camera takes the largest known one, and 1280 x 960 applies only when no clip gives a size.

Hardware encoders take at most 8192 pixels per side. A canvas with a longer side is scaled down as a whole: every column width and row height becomes `size * 8192 / longest side` in whole numbers, rounded down to an even one. The export plan of both implementations names the size before scaling. ProRes and the original tracks in the app have no such limit. Pinned by `fixtures/domain/canvas_limit.json`.

Native preview/export can layer camera-track cuts over this base layout. A camera-track cut is a timeline second plus camera id; during native export, the latest cut at or before the render second focuses that camera full-frame. Without cuts, export uses the base grid layout above. The portable CLI does not currently apply camera-track cuts.

Native export presets are intent labels over native codecs: Original passthrough, Evidence HEVC, Fast Review HEVC, Social 25 MB HEVC, Proxy HEVC, and Master ProRes. The portable CLI exposes `evidence-hevc` as the app-style default plus its existing ffmpeg adapters (`lossless`, `quality`, `review`, `share`) unless a fixture explicitly expands the shared contract. Original passthrough muxing is native-only.

## Export frame rate

Both renderers resolve one constant export rate for the whole movie with the same rule. Pinned by `fixtures/domain/frame_rate.json`, `tests/test_frame_rate.py` and `ExportFrameRateTests`.

- Every readable clip of a rendered camera in the selected clip sets contributes its declared rate (`avg_frame_rate`, else `r_frame_rate` in the CLI; the indexed or nominal rate in the app). A missing rate is simply not a candidate.
- A rate is accepted when it is finite and between 12 and 60 fps inclusive. Anything else is ignored.
- The export rate is the highest accepted rate, rounded half up to three decimals. Order of cameras or clip sets never matters. The slower sources repeat a sample; no source sample is skipped.
- With no accepted rate the export uses 36.027 fps, the Tesla nominal rate. The app no longer falls back to 30.
- The CLI dry-run manifest keeps `fps` and adds a `frame_rate` object (`fps`, `source` of `metadata` or `default`, `mixed`, `accepted_rates`, `ignored_sources`, `policy`). Schema version stays 1.

Intentional adapter difference: the app renders one continuous frame sequence at `index / fps`. The CLI encodes one part per clip set and joins them, so each part gets the difference of the rounded cumulative frame positions (`part_frame_counts`). The joined movie therefore follows the selected intervals to within half a frame instead of gaining up to a frame per part. Genuine gaps between clip sets are not rendered by either path.

## Camera endpoints

No renderer may show a camera's last picture indefinitely after that camera's footage ends, is absent, unreadable or fails. A camera is covered from the start of its clip to the end of its last sample plus the **normal end grace of 0.25 s** (`grace_seconds` in `fixtures/domain/end_grace.json`); beyond that its cell is black while the other cameras keep playing and the movie keeps its full duration. Warnings name the camera and the interval on the movie's clock.

Start of a clip (app): when the first sample comes up to 0.25 s after the first requested time, it is shown from the start, so an ordinary offset is no black flash. A later start is black until the first sample and is reported.

Normal end grace: real clip sets routinely differ per camera by tens of milliseconds (for example 60.03 s front, 59.98 s repeater), and a black frame at every clip boundary would be a visible regression. A stream that ends early therefore holds its last valid sample for 0.25 s past its own end as an ordinary sample hold, which is not reported as a gap. Past the grace the cell is black and the interval (starting at end + 0.25 s) is reported. Truncated or unreadable streams follow the same rule from the point where decoding actually stopped. A camera 0.05 s short is held to the end; one 1.0 s short is black from 0.25 s after its end.

- App: decoders hold a sample only for its own duration once the reader has ended or failed (`ExportSampleHold`). The planner stops requesting a camera 0.25 s after its indexed end. Gaps known up front (absent, unreadable, shorter than the clip set by more than the 0.25 s grace) are reported in preflight and the export log; losses found while decoding (truncated or damaged media, a late start, a picture that cannot be used) are reported in the log after the render, in the result of the export and, with the planned gaps, in the evidence manifest. The log gives the end of the last sample, without the grace.
- App, source gone: a clip that fails and is no longer on disk stops the export instead of rendering black to the end. The footage rendered before is kept as a partial movie and the result says that the recording can no longer be found. A clip that is present but damaged stays a black cell.
- CLI tail policy (`SHORT_STREAM_TAIL_POLICY = "black-after-eof"`): each readable camera is overlaid on a black source of exactly the part duration with `overlay eof_action=pass`, after resampling to the part rate and padding the clip with `tpad=stop_mode=clone:stop_duration=0.25` (the grace). Missing or unreadable cameras are black inputs. The run prints the same warnings.

## Orientation, pixel aspect and colour

Pinned by `fixtures/domain/presentation_size.json`, `tests/test_orientation_colour.py`, `PresentationSizeTests` and `ExportOrientationColourTests`; numbers in [orientation-colour-measurements.md](orientation-colour-measurements.md).

- **Orientation is applied once.** A clip's display matrix (rotation by whole quarter turns, with or without mirroring) is applied exactly once between the stored pixels and every picture the viewer sees or the exporter writes. The stored orientation is never shown. App: the seek image (`AVAssetImageGenerator`), the playback reader and both export decoders (Metal and CPU) deliver the same upright image through `PreviewOrientation.makeReaderOutput`. CLI: FFmpeg's autorotate on each input. Original passthrough does not render: it copies the track and its transform.
- **Pixels are square.** The displayed size is the stored size with the sample aspect ratio applied (a ratio above 1:1 widens, below 1:1 heightens), then turned by the rotation; mirroring never changes it. Both adapters apply it before fitting.
- **Planning uses the displayed size.** Cell and canvas sizes come from the displayed size of the picture, not the stored size. The CLI used the stored width and height, so a rotated clip got a cell of the wrong shape; it now probes rotation and sample aspect ratio (`presentation_dimensions`).
- **Full-frame fit is unchanged.** Each picture is aspect-fitted into its cell without cropping, centred, with black padding; cell layout and camera order are unchanged. Captions, overlays and masks use the cell rectangle and so follow the displayed picture. No shared layout fixture changed.
- **Output colour is limited-range BT.709 SDR.** Primaries, transfer and matrix BT.709, video range (black Y=16, white Y=235 in the file), 8-bit 4:2:0 in HEVC/H.264 and 10-bit 4:2:2 in ProRes, all tagged. Every source is converted to it from its own tags: BT.601 and full-range sources are converted, a source with no tags is taken as BT.709 (what players assume for HD). Transfer is not converted, so the policy covers SDR only; HDR (PQ/HLG) and BT.2020 sources are unsupported and unmeasured.
- **Deliberate differences.** Native decoding of YUV to RGB uses AVFoundation and its resolution of the file's tags; the CLI converts in FFmpeg's scaler (the two agree within 3/255 on the measured patches). Native frames are composited in 8-bit BGRA (the CPU path draws in sRGB-labelled memory, which is an identity on the values); the CLI stays in YUV. ProRes output is 10-bit and reads 1 higher in luma at the top of the range. The CLI resamples with Lanczos and the native exporter with bilinear sampling (see the #37 report). The CLI output is only guaranteed correct for FFmpeg builds that behave as 9.1 does for untagged sources.

## Telemetry readings (app only)

The preview, the native HUD and the evidence files read telemetry through one rule (`TelemetrySource`, `TelemetryReading`); the CLI has no telemetry overlay.

- Source: the clip of the first camera in the order front, back, left_repeater, right_repeater, left, right, left_pillar, right_pillar. Cameras whose clip failed to probe are used only when nothing readable remains. Dictionary order never decides.
- Instant: a reading is looked up at the seconds from the clip's start on the source clock; the sample's date is the clip date plus the sample's own time, shown in the zone the footage was indexed in (the evidence time zone), not the device's current zone.
- Status: `pending` (still reading), `unavailable` (no source, unreadable file, no samples), `current` (timed by the file, nearest sample within 1.0 s), `estimated` (the file had no sample timing; spacing is nominal) and `stale` (nearest sample more than 1.0 s away). Only `current` is shown without a caveat.
- Validity: non-finite numbers are missing, never 0; a genuine 0 stays 0. A coordinate at 0,0 or out of range is "No GPS". Speed is stored in m/s by the file, shown as km/h or mph (x 0.621371).
- Evidence files list only real samples with their own timestamps, so gaps stay visible as gaps; estimated timing is flagged per row and counted in the manifest.

## Output naming and conflicts

Default CLI output names use:

```text
tescam_MODE_START_to_END.mp4
```

where `START` and `END` are contract timestamps. A directory output argument receives the default filename. A non-`.mp4` CLI output path is normalized to `.mp4`.

Output conflicts are handled by policy:

`unique` appends `-2`, `-3`, and so on before the extension.

`overwrite` uses the requested path and lets the export path replace the file.

`error` fails before export work starts.

## Dry-run manifest

Dry-run manifests are JSON objects with `schema_version: 1`. They are intended for fixture parity checks and user-visible preflight output. They include scan summary, duplicate counts, selected range, selected clip sets, layout, dimensions, output path, duplicate policy, output conflict policy, and telemetry capability notes.

Telemetry notes are explicit because the app and CLI intentionally differ here: the native app can burn timestamp, speed, AP, pedal/brake, steering, heading, and route overlays into exports, while the dependency-light CLI does not inspect SEI metadata or render telemetry overlays.

Both Swift and Python implementations must keep the fixture cases under `fixtures/domain/cases` passing before domain behavior changes are accepted.

## Maintaining fixtures

Fixtures under `fixtures/domain/cases/*.json` are the source of truth.
Each fixture carries four expected blocks:

- `expected_scan`; keyed by every duplicate policy
  (`merge-by-time`, `prefer-newest`, `keep-all`); locks `scan_manifest`
  output minus the `schema_version` / `type` envelope
- `expected_layout`; keyed by every profile (`auto`, `legacy4`,
  `sixcam`); locks `layout_manifest` output for that profile
- `expected_selection`; keyed by every duplicate policy; locks
  `selected_sets_manifest` after running `select_clip_sets` over the
  scanned clip-sets with a stub probe (every clip = 60 s)
- `expected_output`; locks `apply_output_conflict_policy` against the
  default filename derived from the fixture's natural clip range:
  the three-step `unique` cascade, the `overwrite` resolution, and the
  typed `RuntimeError` raised by the `error` policy

Authoring a new fixture only requires a minimal skeleton:

```json
{
  "name": "my_fixture",
  "description": "...",
  "schema_version": 1,
  "files": [
    {"path": "SavedClips/2026-01-01_00-00-00-front.mp4"}
  ]
}
```

Drop it under `fixtures/domain/cases/` and run:

```bash
python3 script/regen_fixtures.py
python3 -m unittest tests.test_domain_contract
```

`script/regen_fixtures.py` is idempotent; running it on existing
fixtures produces no diff. Re-run it whenever the contract surfaces
change (`scan_manifest`, `layout_manifest`, `selected_sets_manifest`,
or `apply_output_conflict_policy`), then commit the regenerated
fixtures.

The matching parity tests are:

- `test_shared_scan_fixtures_match_python_manifest_for_all_duplicate_policies`
- `test_shared_layout_fixtures_round_trip_through_scan_then_layout_for_all_profiles`
- `test_shared_selection_fixtures_round_trip_through_select_clip_sets_for_all_duplicate_policies`
- `test_shared_output_fixtures_match_apply_output_conflict_policy_for_all_policies`

Native parity in `TescamTests/TescamTests.swift` covers these surfaces:

- `sharedDomainFixturesMatchNativeScanManifestsForAllDuplicatePolicies`
- `sharedLayoutFixturesMatchNativeLayoutPlan`
- `sharedSelectionFixturesMatchNativeSelectionManifestForAllDuplicatePolicies`
- `sharedOutputFixturesMatchNativeOutputContractForEveryPolicy`

## Implementation ownership

Python owns the portable CLI scan, plan, and ffmpeg render adapters. Swift owns the native app scan, timeline, preview, preflight, and native export path. Shared fixtures are the source of truth when behavior overlaps.
