#!/bin/bash
# Builds and runs script/hidden_camera_harness against six synthetic clips (see #187).
# usage: TESCAM_PRODUCTS=<DerivedData>/Build/Products/Debug script/measure_hidden_cameras.sh <footage folder> [--retire] [focus seconds]
# Make the footage with script/measure_scrub.sh --make. That script also builds this harness,
# so its settings apply here too. HARNESS_CLIP_SECONDS says how long the clips are (default 120).
#
# --retire closes the readers and drops the pictures of the cameras as they are hidden.
# Compare several runs with and without it: memory saved against the longer way back.
set -euo pipefail
export TESCAM_HARNESS=hidden_camera_harness
exec "$(dirname "$0")/measure_scrub.sh" "$@"
