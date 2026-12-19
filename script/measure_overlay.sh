#!/bin/bash
# Builds and runs script/overlay_harness (#31) against the product's own panel code (Tescam/TelemetryPanel.swift).
# usage: script/measure_overlay.sh render <new output folder outside the repo>   synthetic canvases with the panel engraved
#        script/measure_overlay.sh cost                                           old and new drawing cost (about 20 s)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="${TESCAM_HARNESS_BUILD:-$HOME/dev/cache/tescam-harness}"
mkdir -p "$work"
swiftc -O -disable-sandbox "$root/Tescam/TelemetryPanel.swift" "$root/script/overlay_harness/main.swift" -o "$work/overlay_harness"
exec "$work/overlay_harness" "$@"
