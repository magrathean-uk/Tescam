#!/bin/bash
# Builds and runs script/minification_harness (#37): linear sampling (today) against mip-mapped
# trilinear and staged 2x2 reduction, on synthetic fine patterns, with the product's own shader.
# usage: script/measure_minification.sh [frames]   (about 20 s; needs a Metal device, no footage)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
work="${TESCAM_HARNESS_BUILD:-$HOME/dev/cache/tescam-harness}"
mkdir -p "$work"
swiftc -O -disable-sandbox "$root/script/minification_harness/main.swift" -o "$work/minification_harness"
exec "$work/minification_harness" "$root/Tescam/MetalShaders.metal" "${1:-48}"
