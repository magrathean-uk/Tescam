# Tescam

Tescam reads multi-camera dashcam footage. The SwiftUI app ships the native export path. The Python CLI has its own planner and output adapters. An export test in one path cannot establish behaviour in the other.

Use generated clips with known timestamps. Keep the originals unchanged. When testing a missing camera, a gap or an interrupted export, check both timeline alignment and the state of the destination. Avoid displaying or recording personal footage, locations or identifiers.

## Verification

- From the root run `python3 -m unittest tests.test_domain_contract` for shared behaviour or `python3 -m unittest discover tests` for CLI integration.
- For the native app, inspect `docs/development/runbook.md` and use `script/test_native.sh` with the relevant Xcode test selector. Choose one targeted interaction check for a UI change.
- For an export change, inspect the actual result on the affected platform. Record duration, camera layout, expected gaps and any skipped rendering check.

Keep licences with the resources. Keep build products, footage, review evidence and store operations separate from source changes.
