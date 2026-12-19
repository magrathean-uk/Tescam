#!/bin/bash
# Builds and runs script/scrub_harness against six synthetic clips (see #34).
# usage: script/measure_scrub.sh <footage folder> [drag seconds]
# Generate footage outside the repository first, e.g.
#   script/measure_scrub.sh --make <new folder> [clip seconds]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
sources_dir="$root/Tescam"
# TESCAM_HARNESS_RENDERER points at another MetalRenderer.swift to compare against.
if [ "${1:-}" = "--make" ]; then
  out="$2"; secs="${3:-120}"
  [ -e "$out" ] && { echo "$out exists"; exit 1; }
  mkdir -p "$out"
  for i in 1 2 3 4 5 6; do
    ffmpeg -v error -f lavfi -i "testsrc2=s=1920x1080:r=30:d=$secs" -c:v libx264 -preset ultrafast -g 30 -bf 0 -pix_fmt yuv420p "$out/cam$i.mp4"
  done
  exit 0
fi
work="${TESCAM_HARNESS_BUILD:-$HOME/dev/cache/tescam-harness}"
mkdir -p "$work"
# Models.swift imports the local telemetry package: build it as a module first.
swiftc -parse-as-library -emit-module -emit-library -static -module-name TescamTelemetry -swift-version 5 \
  -o "$work/libTescamTelemetry.a" -emit-module-path "$work/TescamTelemetry.swiftmodule" \
  "$root"/Packages/TescamTelemetry/Sources/TescamTelemetry/*.swift
swiftc -O -default-isolation MainActor -swift-version 5 -I "$work" -L "$work" -lTescamTelemetry -o "$work/scrub_harness" \
  "$root/script/scrub_harness/main.swift" "${TESCAM_HARNESS_RENDERER:-$sources_dir/MetalRenderer.swift}" \
  "$sources_dir/PlaybackFrameIdentity.swift" "$sources_dir/Models.swift"
exec "$work/scrub_harness" "$@"
