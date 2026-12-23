# Development runbook

These instructions are for maintainers authorised to work on Tescam under the [repository licence](../../LICENSE). Run commands from the repository root. Product usage is in [README.md](../../README.md).

## Python CLI

Use Python 3.9 or newer. The package declares no runtime Python dependencies. Install into an active virtual environment when package installation is needed. An editable install needs pip 21.3 or newer:

```sh
python3 -m pip install --upgrade pip
python3 -m pip install -e .
```

The repository entry point is `./tescam-cli`; `python3 tescam.py` and `./tescam.sh` call the same module. The installed command is `tescam-cli`.

Planning and rendering need `ffmpeg` and `ffprobe` on `PATH`, or explicit `--ffmpeg` and `--ffprobe` paths. The `evidence-hevc`, `quality` and `lossless` modes need an FFmpeg build with `libx265`; `review` and `share` also accept VideoToolbox.

```sh
./tescam-cli /path/to/Tescam --dry-run-json manifest.json
```

This scans and writes a plan without rendering. The CLI defaults to `evidence-hevc`. Native Original passthrough, camera-track cuts and telemetry engraving remain app features.

## Validation

Choose the smallest existing check for the changed boundary. If a batch needs an integrated suite, run it once for the affected stack. A passing CI or local result counts when it covers the same code, platform and behaviour. After a fix, rerun the affected check and reuse the rest of the evidence.

| Change | Check |
| --- | --- |
| Shared scan, layout, selection or output rules | `python3 -m unittest tests.test_domain_contract tests.test_frame_rate tests.test_export_endpoints tests.test_orientation_colour` |
| Python CLI or rendering | Affected `unittest` module for a small fix. `python3 -m unittest discover tests` for the integrated change, including FFmpeg integration when relevant. |
| Native app | `script/test_native.sh TEST_SELECTOR` for a small fix. `script/test_native.sh` for the integrated macOS unit suite. Also `python3 -m unittest tests.test_codebase_invariants`, which compares Swift source text and needs neither Xcode nor FFmpeg. |
| Changed app interaction | One direct check on the affected platform or one named UI test. |
| Documentation or whitespace | `git diff --check` for unstaged edits, `git diff --cached --check` for staged work, `git diff --check origin/main...HEAD` for commits. |

Integration tests require FFmpeg and FFprobe; tests with missing tools can be skipped. Real-footage tests have additional source and render opt-ins described in `tests/test_integration.py`. Check the test output before claiming that a lane passed.

There is no dedicated lint, formatter or Python typecheck configuration. Use the existing checks instead of inventing a canonical lint command.

Shared changes must update [the domain contract](../architecture/domain-contract.md), fixtures in `fixtures/domain/cases/`, and Python and Swift coverage. Show the differences first, then store them:

```sh
PYTHONPATH=. python3 script/regen_fixtures.py
PYTHONPATH=. python3 script/regen_fixtures.py --write
python3 -m unittest tests.test_domain_contract
```

The script stores whatever the Python code gives, so check each difference against the contract before `--write`. Fixture parity, native tests and a successful build do not establish ordinary-user or device acceptance.

## Native app

Use Xcode on macOS. A clean checkout needs no other setup:

```sh
TESCAM_NO_SIGNING=1 script/test_native.sh
TESCAM_NO_SIGNING=1 script/build_and_run.sh
```

`TESCAM_NO_SIGNING=1` turns signing off with the same build settings as the native workflow. Leave it out to sign with the project's team. An unsigned build has no sandbox entitlements, so it does not establish signed-app behaviour.

Both native scripts source `TESCAM_BUILD_ENV` when set, and stop if that file does not exist. Otherwise they source `.cache/build-env.sh` in the checkout when it exists; Git ignores that folder. Build output goes to `TESCAM_DERIVED_DATA`, then a folder inside `XCODE_DERIVED_DATA_PATH`, then a folder inside `build/`, which Git ignores.

The test script invokes Xcode once and defaults to `TescamTests`. Supply a selector to run only a test or target. For example, `script/test_native.sh TescamUITests/TescamUITests/testSampleMacEventBrowserNavigates` runs the named Mac interaction test. The run script stops an existing Tescam process, builds the macOS app and launches it.

The project contains `Tescam` and `Tescam iPad` schemes. The local scripts above target macOS. For mobile UI boundaries and source registration, see [the iOS/iPadOS guide](../architecture/ios-ipados-app.md).

Native export is the app's shipping export path. Keep export plans, preflight, preview layouts and camera controls aligned. The 4-camera grid has two columns and two rows; the 6-camera grid has three columns and two rows. The cameras of the selected range choose the grid. Missing cameras use black placeholders.

After a change to scrubbing or to the preview's frame cache, compare the numbers before and after on a Mac: build the app once, make six synthetic clips with `script/measure_scrub.sh --make <new folder outside Git>`, then run `TESCAM_PRODUCTS=<DerivedData>/Build/Products/Debug script/measure_scrub.sh <folder>`. It drags a playhead across all six and prints the pending decodes, the time spent on the main thread, the memory held and how long the final picture took. `TESCAM_HARNESS_RENDERER` measures another version of `MetalRenderer.swift` against the same sources.

## Debugging and acceptance

`TescamUITests/TescamUITests/testDesignReviewScreenshots` captures the empty state and the loaded Demo workspace with its disabled export control on macOS as test attachments, next to the five App Store scenes. Debug builds on iOS and macOS also take the scenes through `TESCAM_SCREENSHOT_SCENE` (`01-overview` to `05-export`, and `06-export-status`, which exports into `TESCAM_DEBUG_EXPORT_DIR` or the temporary folder) together with `TESCAM_UI_TEST_MODE=sample`. Demo cannot export (#24): with Demo only, `05-export` shows the disabled export control and its Demo explanation and `06-export-status` does nothing; give `TESCAM_DEBUG_SOURCE` synthetic footage (and no `sample` mode) to take both scenes from a real export. `testSourceExportStatusScreenshot` does the same in XCUITest when `TESCAM_DEBUG_SOURCE` is set in the environment that runs the tests.

App Store sets use synthetic road footage, never real recordings: `python3 script/make_store_demo_footage.py <new folder outside Git>` draws six camera views of an empty three-lane road with FFmpeg (no people, plates, places or brands). Capture the five scenes with `TESCAM_DEBUG_SOURCE` pointing at that folder and `TESCAM_SCREENSHOT_SCENE` set, as opaque PNGs into `marketing/screenshots/raw/{iphone,ipad,mac}`: the iPhone 17 Pro Max simulator gives 1320x2868 and the iPad Pro 13-inch 2064x2752, with the footage copied into the app's Documents folder. On the Mac, build Debug with `CODE_SIGN_ENTITLEMENTS= ENABLE_APP_SANDBOX=NO` so the capture build can read the folder, launch it with `-AppleAccentColor 4 -AppleAquaColorVariant 1` so a Graphite system accent still renders the active window in colour, and take the window by its ID with `screencapture -o -l`, so other windows on the screen never enter the image. Then frame and check them with the shared `asc-screens` tool: `asc-screens --config marketing/screenshots/asc-screens.json` and `asc-screens --check marketing/screenshots/asc_out/en-GB/<family>`. Captions live in `marketing/screenshots/copy.json` and name no third-party brand.

Debug builds accept `TESCAM_DEBUG_SOURCE` for a local source folder. `TESCAM_UI_TEST_MODE=blank` exercises onboarding; `TESCAM_UI_TEST_MODE=sample` supplies the sample timeline. Keep diagnostics local. After a failed or cancelled export read the export log: on the Mac in View > Application Logs, where **Reveal Export Log** shows the file in Finder; on iPhone and iPad under Support > Export Log, in the source menu and on the start screen, where it can be shared. The file is `Tescam/native-export.log` in the app's caches folder and holds the last export only.

For moving, shareable acceptance footage, install FFmpeg with `libx264` and run:

```sh
python3 script/make_incident_sample.py "$TMPDIR/tescam-incident-sample"
```

The destination must be a new directory outside a Git checkout; choose a different name or remove your own disposable sample before re-running. Open its `four-camera` or `six-camera` folder with the app's normal Open Folder action. Each contains two synthetic events, with the second missing one angle. The first trigger is `2026-01-01 00:00:06`, so a five-second pre/post selection spans `00:00:01` to `00:00:11`; the second trigger is `00:00:26`. The coloured moving blocks, camera labels and frame/time markers are generated, with no real footage, location or device identifiers. Event times and structure are repeatable; encoded bytes can vary with FFmpeg versions. Keep generated media outside Git.

For playback, layout or export changes, verify the affected step with representative footage. Reuse the recorded incident journey for steps that still match. Repeat on another platform, orientation or appearance when it would exercise a different path or layout affected by the patch. Use the signed-device sitting for behaviour the local evidence cannot establish, such as the physical source grant or device Share.

## Existing CI

The Python workflow runs the full unittest suite on Python 3.10 and 3.12 after installing FFmpeg and the package. The native workflow builds on `macos-26` with signing disabled and runs `TescamTests`. It does not run the local UI test lane.

These descriptions refer to [.github/workflows/python-tests.yml](../../.github/workflows/python-tests.yml) and [.github/workflows/native-tests.yml](../../.github/workflows/native-tests.yml). Do not treat a workflow description as evidence of a current green run.

## Releases

Keep release records in [docs/development/](.). Compare the Xcode project's version and build with those records before authorised release work. Store status in those files is a recorded snapshot, not a live App Store query.

Signing, uploads, publication and production access require their existing authority. Keep platform bundle identifiers, screenshots and App Store Connect operations separate. Do not replace owner holds with historical instructions.

## Optional local hook

`script/pre-commit.example.sh` (repository root) offers a Python test lane, staged whitespace check and a DerivedData cache tripwire. Hook installation is opt-in. It does not replace the native lane and is not installed automatically by the project.
