#!/bin/bash
# Builds and runs script/scrub_harness against six synthetic clips (see #34).
# usage: TESCAM_PRODUCTS=<DerivedData>/Build/Products/Debug script/measure_scrub.sh <footage folder> [drag seconds]
# Generate footage outside the repository first, e.g.
#   script/measure_scrub.sh --make <new folder> [clip seconds]
#
# The Xcode products folder supplies the compiled packages (build the app once first).
# Ends with status 1, after the whole report, when the picture after the drag never came,
# was wrong or lost a camera, and with status 2 when nothing was measured. HARNESS_SEED chooses another sequence of jumps (default 1),
# HARNESS_CLIP_SECONDS says how long the clips are (default 120).
# TESCAM_HARNESS_RENDERER points at another MetalRenderer.swift to compare against.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" = "--make" ]; then
  out="$2"; secs="${3:-120}"
  [ -e "$out" ] && { echo "$out exists"; exit 1; }
  mkdir -p "$out"
  for i in 1 2 3 4 5 6; do
    ffmpeg -v error -f lavfi -i "testsrc2=s=1920x1080:r=30:d=$secs" -c:v libx264 -preset ultrafast -g 30 -bf 0 -pix_fmt yuv420p "$out/cam$i.mp4"
  done
  exit 0
fi
products="${TESCAM_PRODUCTS:-}"
[ -n "$products" ] || { echo "set TESCAM_PRODUCTS to the Xcode Build/Products/Debug folder" >&2; exit 2; }
# Whatever stops the script before the measurement is no result of it.
trap 'exit 2' ERR
work="${TESCAM_HARNESS_BUILD:-$root/build/harness}"
# Another folder in script/ with a harness; measure_hidden_cameras.sh sets it.
harness="${TESCAM_HARNESS:-scrub_harness}"
case "$harness" in
  scrub_harness|hidden_camera_harness) ;;
  *) echo "Unknown measurement program." >&2; exit 2 ;;
esac
mkdir -p "$work"
# Every app source except the entry points, so a new file never has to be named here.
files=("$root/script/$harness/main.swift" "${TESCAM_HARNESS_RENDERER:-$root/Tescam/MetalRenderer.swift}")
while IFS= read -r file; do
  case "${file##*/}" in
    Main.swift|IPadMain.swift|*_iPad.swift|MetalRenderer.swift) ;;
    *) files+=("$file") ;;
  esac
done < <(find "$root/Tescam" -name '*.swift')
swiftc -O -disable-sandbox -profile-generate -swift-version 6 -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances \
  -enable-upcoming-feature MemberImportVisibility -suppress-warnings -module-name Tescam \
  -I "$products" -F "$products/PackageFrameworks" -F "$products" \
  -Xlinker -rpath -Xlinker "$products/PackageFrameworks" -Xlinker -rpath -Xlinker "$products" \
  -o "$work/$harness" "${files[@]}" \
  "$products/TescamTelemetry.o" "$products/MagratheanStats.o" "$products/MagratheanTelemetry.o" \
  "$products/SentryCppHelper.o" -framework Sentry
LLVM_PROFILE_FILE=/dev/null exec "$work/$harness" "$@"
