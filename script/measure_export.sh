#!/bin/bash
# Builds the standalone driver script/export_harness (the real NativeExportController, no UI)
# and prints its path. Measurement tool for #36/#37; nothing here ships.
#
#   TESCAM_PRODUCTS=<DerivedData>/Build/Products/Debug script/measure_export.sh [output binary]
#
# The Xcode products folder supplies the compiled local packages (build the app once first).
# Run the result with LLVM_PROFILE_FILE=/dev/null from a folder that holds MetalShaders.metal
# (this script copies it next to the binary); see script/measure_orientation.py.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
products="${TESCAM_PRODUCTS:?set TESCAM_PRODUCTS to the Xcode Build/Products/Debug folder}"
out="${1:-$HOME/dev/cache/tescam-harness/export_harness}"
mkdir -p "$(dirname "$out")"
cd "$root"
files=$(find Tescam -name '*.swift' | grep -v -E '/Main.swift|IPadMain|_iPad')
# shellcheck disable=SC2086
swiftc -profile-generate -disable-sandbox -swift-version 5 -default-isolation MainActor \
  -enable-upcoming-feature MemberImportVisibility -Onone -module-name Tescam \
  -I "$products" -F "$products/PackageFrameworks" -F "$products" \
  -Xlinker -rpath -Xlinker "$products/PackageFrameworks" -Xlinker -rpath -Xlinker "$products" \
  -o "$out" $files script/export_harness/main.swift \
  "$products/TescamTelemetry.o" "$products/MagratheanStats.o" "$products/MagratheanTelemetry.o" \
  "$products/SentryCppHelper.o" -framework Sentry 2>&1 | grep -E ' error' || true
cp Tescam/MetalShaders.metal "$(dirname "$out")/"
echo "$out"
