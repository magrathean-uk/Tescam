# Development runbook

These instructions are for maintainers authorised to work on Tescam under the [repository licence](../../LICENSE). Run commands from the repository root. Product usage is in [README.md](../../README.md).

## Python CLI

Use Python 3.11 or newer. The package does not install on 3.10 or older, which no longer get security fixes; hosted runs test 3.11, 3.13 and 3.15. The package declares no runtime Python dependencies. Install into an active virtual environment when package installation is needed. An editable install needs pip 21.3 or newer:

```sh
python3 -m pip install --upgrade pip
python3 -m pip install -e .
```

The repository entry point is `./tescam-cli`; `python3 tescam.py` and `./tescam.sh` call the same module. The installed command is `tescam-cli`.

Planning and rendering need `ffmpeg` and `ffprobe` on `PATH`, or explicit `--ffmpeg` and `--ffprobe` paths. The `evidence-hevc`, `quality` and `lossless` modes need an FFmpeg build with `libx265`; `review` and `share` also accept VideoToolbox.

```sh
./tescam-cli /path/to/Tescam --dry-run-json manifest.json
```

This scans and writes a plan without rendering. The CLI defaults to `evidence-hevc`. Telemetry engraving is an app feature.

## Validation

Choose the smallest existing check for the changed boundary. If a batch needs an integrated suite, run it once for the affected stack. A passing CI or local result counts when it covers the same code, platform and behaviour. After a fix, rerun the affected check and reuse the rest of the evidence.

| Change | Check |
| --- | --- |
| Shared scan, layout, selection or output rules | `python3 -m unittest tests.test_domain_contract tests.test_frame_rate tests.test_export_endpoints tests.test_orientation_colour` |
| Python CLI or rendering | Affected `unittest` module for a small fix. `python3 -m unittest discover tests` for the integrated change, including FFmpeg integration when relevant. |
| Native app | `script/test_native.sh TEST_SELECTOR` for a small fix. `script/test_native.sh` for the integrated macOS unit suite. Also `python3 -m unittest tests.test_codebase_invariants`, which compares Swift source text and needs neither Xcode nor FFmpeg. |
| Changed app interaction | One direct check on the affected platform or one named UI test. |
| Documentation or whitespace | `git diff --check` for unstaged edits, `git diff --cached --check` for staged work, `git diff --check origin/main...HEAD` for commits. |

Integration tests require FFmpeg and FFprobe; without them the rendering tests are skipped and the run still ends with OK. Set `TESCAM_REQUIRE_FFMPEG=1` for a run that is meant to cover rendering: `tests.test_required_tools` then fails when FFmpeg, FFprobe, `libx264` or `libx265` is missing. The hosted Linux run sets it. Real-footage tests read only the folder named in `TESCAM_REAL_FOOTAGE_SOURCE`; rendering has a further opt-in described in `tests/test_integration.py`. Check the test output before claiming that a lane passed.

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

Native tests that need something the computer lacks are shown as skipped, with the reason: a Metal device, a hardware encoder for H.265 and H.264, FFmpeg, or real recordings. `TEST_RUNNER_TESCAM_WITHOUT_METAL=1` shows on any Mac which tests are skipped without a Metal device. Real recordings are private and have no default folder. Name one for a run, with the `TEST_RUNNER_` prefix that `xcodebuild` needs to pass a variable to the tests:

```sh
TEST_RUNNER_TESCAM_REAL_FOOTAGE_SOURCE=/path/to/recordings TEST_RUNNER_TESCAM_REAL_FOOTAGE_NATIVE_EXPORT=1 script/test_native.sh
```

The folder alone scans it. `TESCAM_REAL_FOOTAGE_NATIVE_EXPORT=1` also exports up to 10 seconds as H.265. `TESCAM_REAL_FOOTAGE_SCALE_EXPORT=1` renders 12 clip sets, about 12 minutes of footage, which takes a while; `TESCAM_REAL_FOOTAGE_SCALE_SET_LIMIT` changes that number (6 to 60). Each of them needs the same prefix.

Both native scripts source `TESCAM_BUILD_ENV` when set, and stop if that file does not exist. Otherwise they source `.cache/build-env.sh` in the checkout when it exists; Git ignores that folder. Build output goes to `TESCAM_DERIVED_DATA`, then a folder inside `XCODE_DERIVED_DATA_PATH`, then a folder inside `build/`, which Git ignores.

The test script invokes Xcode once and defaults to `TescamTests`. Supply a selector to run only a test or target. For example, `script/test_native.sh TescamUITests/TescamUITests/testSampleMacEventBrowserNavigates` runs the named Mac interaction test. The run script stops an existing Tescam process, builds the macOS app and launches it.

The project contains the `Tescam` and `Tescam iPad` schemes. To check mobile export controls, run `TESCAM_NO_SIGNING=1 script/test_native.sh TescamMobileUITests`. The command uses an iPhone 17 simulator and then an iPad Pro 11-inch (M5) simulator. Set `TESCAM_PHONE_SIM` and `TESCAM_PAD_SIM` to use other names. The tests change the codec, panel, speed unit and evidence choices and check that controls stay in reach upright and sideways with larger text. Demo disables export and explains why. Check the plan and the position of the panel with generated footage. See the [iOS and iPadOS guide](../architecture/ios-ipados-app.md) for the view boundaries and source registration.

Native export is the app's shipping export path. Keep export plans, preflight, preview layouts and camera controls aligned. The 4-camera grid has two columns and two rows; the 6-camera grid has three columns and two rows. The cameras of the selected range choose the grid. Missing cameras use black placeholders.

After a change to scrubbing or to the preview's frame cache, compare the numbers before and after on a Mac: build the app once, make six synthetic clips with `script/measure_scrub.sh --make <new folder outside Git>`, then run `TESCAM_PRODUCTS=<DerivedData>/Build/Products/Debug script/measure_scrub.sh <folder>`. It drags a playhead across all six and prints the pending decodes, the time spent on the main thread, the memory held and how long the final picture took. It ends with status 1, after the whole report, when that picture never came, was wrong or lost a camera. The same `HARNESS_SEED` gives the same jump order. Compare runs of the same length and check how many steps each managed. Setup errors return 2. `TESCAM_HARNESS_RENDERER` measures another version of `MetalRenderer.swift` against the same sources.

`script/measure_hidden_cameras.sh <folder>` uses the same clips and products folder to measure what the hidden cameras hold while one camera fills the preview: open readers, pending decodes, shown pictures, cached bytes and the memory of the process, for the grid, a long focus, a seek, a memory warning and the way back, with the delay until all cameras show their pictures again. It does this during playback and then paused, where only a kept picture is there at once. Run it with and without `--retire`, which gives up what the hidden cameras hold, and compare.

## Debugging and acceptance

`TescamUITests/TescamUITests/testDesignReviewScreenshots` captures the empty state and the loaded Demo workspace with its disabled export control on macOS as test attachments, next to the five App Store scenes. Debug builds on iOS and macOS also take the scenes through `TESCAM_SCREENSHOT_SCENE` (`01-overview` to `05-export`, and `06-export-status`, which exports into `TESCAM_DEBUG_EXPORT_DIR` or the temporary folder) together with `TESCAM_UI_TEST_MODE=sample`. Demo cannot export (#24): with Demo only, `05-export` shows the disabled export control and its Demo explanation and `06-export-status` does nothing; give `TESCAM_DEBUG_SOURCE` synthetic footage (and no `sample` mode) to take both scenes from a real export. `testSourceExportStatusScreenshot` does the same in XCUITest when `TESCAM_DEBUG_SOURCE` is set in the environment that runs the tests.

App Store sets use synthetic road footage, never real recordings: `python3 script/make_store_demo_footage.py <new folder outside Git>` draws six camera views of an empty three-lane road with FFmpeg (no people, plates, places or brands). Capture the five scenes with `TESCAM_DEBUG_SOURCE` pointing at that folder and `TESCAM_SCREENSHOT_SCENE` set, as opaque PNGs into `marketing/screenshots/raw/{iphone,ipad,mac}`: the iPhone 17 Pro Max simulator gives 1320x2868 and the iPad Pro 13-inch 2064x2752, with the footage copied into the app's Documents folder. On the Mac, build Debug with `CODE_SIGN_ENTITLEMENTS= ENABLE_APP_SANDBOX=NO` so the capture build can read the folder, launch it with `-AppleAccentColor 4 -AppleAquaColorVariant 1` so a Graphite system accent still renders the active window in colour, and take the window by its ID with `screencapture -o -l`, so other windows on the screen never enter the image. Then frame and check them with the shared `asc-screens` tool: `asc-screens --config marketing/screenshots/asc-screens.json` and `asc-screens --check marketing/screenshots/asc_out/en-GB/<family>`. Captions live in `marketing/screenshots/copy.json` and name no third-party brand.

Debug builds accept `TESCAM_DEBUG_SOURCE` for a local source folder. `TESCAM_UI_TEST_MODE=blank` exercises onboarding. `TESCAM_UI_TEST_MODE=sample` supplies the 30-second demo. `TESCAM_UI_TEST_MODE=long-sample` starts at 10:15 on a 20-minute timeline. Keep diagnostics local. After a blocked, failed or cancelled export read the export log: on the Mac in View > Application Logs, where **Reveal Export Log** shows the file in Finder; on iPhone and iPad under Support > Export Log, in the source menu and on the start screen, where it can be shared. The file is `Tescam/native-export.log` in the app's caches folder and holds the last attempt only, also one that was blocked before it started. When the file cannot be written, the app shows the log from memory. It remembers only that the write failed, so after a restart it shows no log until the next attempt. It names files, cameras and recording times, but no folders.

For moving, shareable acceptance footage, install FFmpeg with `libx264` and run:

```sh
python3 script/make_incident_sample.py "$TMPDIR/tescam-incident-sample"
```

The destination must be a new directory outside a Git checkout; choose a different name or remove your own disposable sample before re-running. Open its `four-camera` or `six-camera` folder with the app's normal Open Folder action. Each contains two synthetic events, with the second missing one angle. The first trigger is `2026-01-01 00:00:06`, so a five-second pre/post selection spans `00:00:01` to `00:00:11`; the second trigger is `00:00:26`. The coloured moving blocks, camera labels and frame/time markers are generated, with no real footage, location or device identifiers. Event times and structure are repeatable; encoded bytes can vary with FFmpeg versions. Keep generated media outside Git.

For playback, layout or export changes, verify the affected step with representative footage. Reuse the recorded incident journey for steps that still match. Repeat on another platform, orientation or appearance when it would exercise a different path or layout affected by the patch. Use the signed-device sitting for behaviour the local evidence cannot establish, such as the physical source grant or device Share.

## Existing CI

The Python workflow runs the full unittest suite on Linux with Python 3.11, 3.13 and 3.15 after installing FFmpeg and the package. On macOS and Windows it runs only the quick modules for publishing a movie, scanning and the shared rules, without FFmpeg, and starts the launcher once with `--help`. Rendering on those two systems is not tested.

The native workflow runs `TescamTests` on `xcode-27` with signing disabled, tests the telemetry parser package, and builds the iPhone and iPad app in Release. It names its Xcode version in `DEVELOPER_DIR`. When the unit tests fail, the run keeps their result bundle for 14 days as `TescamTests-xcresult`. It does not run the UI tests, neither those of the Mac app nor those of the iPhone and iPad app.

On a pull request the two Mac jobs are skipped when every changed file is on the short list of paths in the `changes` job of the native workflow: documents, store and brand pictures, and the Python CLI with its tests and scripts. Any other file runs them, including the shared fixtures and the workflows. Runs on `main` always include them. When the Mac build or tests start to read a listed path, take it off the list.

Dependabot proposes updates for the workflow actions and the Python build tools once a month. It does not cover the Swift packages, see [Releases](#releases).

These descriptions refer to [.github/workflows/python-tests.yml](../../.github/workflows/python-tests.yml) and [.github/workflows/native-tests.yml](../../.github/workflows/native-tests.yml). Do not treat a workflow description as evidence of a current green run.

## Releases

Keep release records in [docs/development/](.). Compare the Xcode project's version and build with those records before authorised release work. Store status in those files is a recorded snapshot, not a live App Store query.

Signing, uploads, publication and production access require their existing authority. Keep platform bundle identifiers, screenshots and App Store Connect operations separate. Do not replace owner holds with historical instructions.

Releases are built with Xcode 27.3. `script/release.sh` stops with any other version; raise the number there and here together. The hosted runs use the same Xcode, named by `DEVELOPER_DIR` in the native workflow; raise it together with the script. No hosted run covers the UI tests, so run `script/test_native.sh TescamUITests` and `script/test_native.sh TescamMobileUITests` once with the release Xcode for each version and note the results in the release record.

The version of sentry-cocoa that the apps contain is recorded in `Tescam.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`. To raise it, choose File > Packages > Update to Latest Package Versions in Xcode, read the changes of the new version, and commit the file on its own.

Before step 1 of an update, prepare the store pictures and the release notes:

- **Screenshots.** Take new pictures for every family before the next store update. The sets in `marketing/screenshots/asc_out/en-GB/` show the interface before the source menu, the camera captions, the single-camera view and the export plan (see `mac/01-overview.png`). Capture them from generated road footage as described under [Debugging and acceptance](#debugging-and-acceptance).
- **Mac icon.** The five Mac pictures still show an old icon that differs from the app's. `marketing/screenshots/asc-screens.json` already points at the icon that ships, so run `asc-screens --config marketing/screenshots/asc-screens.json`, check the Dock icon in each Mac picture, commit the images and upload them with the submission.
- **Release notes and privacy.** Compare What's New and the privacy section of the store description with `Tescam/Resources/PrivacyInfo.xcprivacy` whenever the manifest has changed. The iPhone and iPad notes of 2027.1.0 said that data was unchanged although that version began to send usage counts and crash reports there. The Mac app sent neither, up to and including 2027.1.1. The correcting sentences are under [Texts for the next version](current-asc-platform-version.md#texts-for-the-next-version) and go in with the next version.

1. Merge the version, the build number and the `CHANGELOG.md` heading `## <version> (build <build>)` to `main`, and wait for both workflows to finish.
2. `script/release.sh check` stops unless the tree is clean, the commit is on `main`, both workflows are green for exactly this commit, the changelog names the version, the package versions are tracked and the release Xcode is selected.
3. `script/release.sh archive` repeats the check, then archives and exports both apps into `build/release/<version>-<build>/` with `script/ExportOptions.plist`. It uploads nothing.
4. With approval, upload the two exported packages and submit them. Use the [texts for the next version](current-asc-platform-version.md#texts-for-the-next-version) as long as that section exists. For an update, choose the phased release in App Store Connect. For a change that touches exports, times or stored settings, also choose the manual release, so that approval alone does not publish it.
5. `script/release.sh finish` sends the crash symbols of both archives and creates the tag locally. Its last line says whether the symbols were sent or skipped (`SKIP_DSYM_UPLOAD=1`), and whether the tag is new or already named this commit. A failed upload stops it before the tag. Pushing the tag is a separate, approved step.
6. Update the release record. One day after the version is available, look at the new crash groups of the iPhone and iPad app and of the Mac app. Mac versions up to 2027.1.1 have no network access and send no crash reports; their crashes are in Xcode's Organizer. The person who submitted the version does this.

### When a released version is bad

The App Store cannot return people to an older version. Stop the spread first, then ship a higher version.

- **Not released yet:** remove the version from review in App Store Connect, or do not release it if it is approved and waits for a manual release.
- **Phased release running:** pause it on the version's page. A pause can last 30 days in total. It stops only automatic updates: anybody can still get the version from the App Store page. A phased release reaches all automatic updates after seven days.
- **Wrong times or pictures in exports, lost files, or a crash at launch:** take the app off sale under Pricing and Availability until the corrected version is approved. People who already have the app keep it.
- **Corrected version:** find the last good tag, compare it with `git diff <tag> -- Tescam Packages tescam_cli`, and take the bad change back on `main`. Raise the version and the build number; both must be higher than in the bad version. The corrected version must read settings and folder bookmarks that the bad one wrote. Then follow the steps above.
- **Faster review:** after submitting, ask Apple for an [expedited review](https://developer.apple.com/contact/app-store/?topic=expedite) and name the fault and how to reproduce it.
- **People who used the bad version:** if exports can be wrong, say in What's New which versions and exports are affected and that they should be made again from the original recordings.

## Optional local hook

`script/pre-commit.example.sh` runs the Python tests and a whitespace check of the staged changes. Hook installation is opt-in. It does not replace the native lane and is not installed automatically by the project.
