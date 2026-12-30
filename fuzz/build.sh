#!/usr/bin/env bash
# Builds the Tescam fuzz targets with -sanitize=fuzzer,address and copies the binaries to $FZ/bin/<target>.
# Run from anywhere on a Linux build host (x86_64), or inside the swift:6.4.4-resolute container (x86_64 or aarch64; see
# fuzz/Containerfile). Idempotent.
#
#   FZ                 output root        (default ~/.cache/tescam-fuzz)
#   FUZZ_SWIFT_ROOT    toolchain install  (default ~/.cache/fuzz-swift-toolchain, read-only reuse if 6.4 or later is already there)
#   SWIFT_VERSION      release to install when no suitable swiftc is on PATH (default 6.4.4)
#   FUZZ_JOBS          parallel build jobs (default 4)
#   FUZZ_TARGETS       space separated subset to build (default: all)
#   FUZZ_SWIFTPM_CACHE SwiftPM cache dir (default $FZ/cache)
# Also builds mp4_dump (plain build, no sanitizer runtime) for fuzz/differential.py into $FZ/bin/mp4_dump, unless
# FUZZ_TARGETS leaves it out. Next to each binary, <target>.build.json records what that binary was built from
# (fuzz/provenance.py). A target that is asked for and fails leaves no binary; one that is not asked for stays as it is.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FZ="${FZ:-$HOME/.cache/tescam-fuzz}"
JOBS="${FUZZ_JOBS:-4}"
read -r -a targets <<< "${FUZZ_TARGETS:-mp4_telemetry mp4_dump}"
[ "${#targets[@]}" -gt 0 ] || { echo "build: select a target" >&2; exit 2; }
for t in "${targets[@]}"; do
  case "$t" in
    mp4_dump|mp4_telemetry) ;;
    *) echo "build: unknown target $t" >&2; exit 2 ;;
  esac
done
ROOT="${FUZZ_SWIFT_ROOT:-$HOME/.cache/fuzz-swift-toolchain}"

# --- toolchain: a Swift 6.4 or later already on PATH (container), else the shared swift.org install (installed only if missing) ---
# fuzz/Package.swift has tools version 6.4, which an older release refuses to read.
suitable() { command -v "$1" >/dev/null 2>&1 && "$1" --version 2>&1 | grep -Eq 'Swift version 6\.([4-9]|[1-9][0-9])'; }
if ! suitable swiftc; then
  if suitable "$ROOT/current/usr/bin/swiftc"; then
    echo "using the existing toolchain in $ROOT/current (read-only)"
  else
    FUZZ_SWIFT_ROOT="$ROOT" bash "$HERE/install-toolchain.sh"
  fi
  export PATH="$ROOT/current/usr/bin:$PATH"
  if [ -d "$ROOT/deps/usr/lib" ]; then
    export LD_LIBRARY_PATH="$ROOT/deps/usr/lib/$(uname -m)-linux-gnu:${LD_LIBRARY_PATH:-}"
  fi
fi
COMPILER="$(swiftc --version | head -1)"
echo "$COMPILER"
command -v python3 >/dev/null || { echo "build: python3 is missing, it records what each binary was built from" >&2; exit 1; }

mkdir -p "$FZ/bin" "$FZ/build" "$FZ/cache" "$FZ/tmp"
FZ="$(cd "$FZ" && pwd)"
export TMPDIR="${TMPDIR:-$FZ/tmp}"

# Known product bugs (fuzz/README.md, "Known findings"): by default the fuzz build uses a patched COPY of the product
# package (fuzz/patches/*.patch, `git apply`, no repository needed) so the campaign does not burn its cores re-finding
# crashes that are already written up. FUZZ_STRICT=1 or FUZZ_APPLY_KNOWN_FIXES=0 builds the product source exactly as it is.
# The checkout is never modified. The record of each binary says which one it was built from.
rm -f "$FZ/bin/VARIANT"   # written by earlier versions of this script, for all binaries at once
PROVENANCE="$HERE/provenance.py"
VARIANT=product
if [ "${FUZZ_STRICT:-0}" != 1 ] && [ "${FUZZ_APPLY_KNOWN_FIXES:-1}" = 1 ] && compgen -G "$HERE/patches/*.patch" >/dev/null; then
  VARIANT=patched
fi
echo "variant: $VARIANT"
# Taken before anything is copied or compiled, so that an edit during the build makes the binary stale.
SOURCES=()
for t in "${targets[@]}"; do SOURCES+=("$(python3 -I "$PROVENANCE" source "$t" "$VARIANT")"); done

if [ "$VARIANT" = patched ]; then
  PATCHED="$(mktemp -d "$FZ/tmp/patched.XXXXXXXX")"
  trap 'rm -rf "$PATCHED"' EXIT
  mkdir -p "$PATCHED/Packages/TescamTelemetry" "$PATCHED/fuzz"
  package="$HERE/../Packages/TescamTelemetry"
  cp -R "$package"/{Package.swift,Sources} "$PATCHED/Packages/TescamTelemetry/"
  if [ -d "$package/Tests" ]; then cp -R "$package/Tests" "$PATCHED/Packages/TescamTelemetry/"; fi
  cp -R "$HERE"/{Package.swift,Sources} "$PATCHED/fuzz/"
  for p in "$HERE"/patches/*.patch; do
    echo "applying $(basename "$p")"
    (cd "$PATCHED" && git apply --whitespace=nowarn "$p")
  done
  HERE="$PATCHED/fuzz"
fi

cd "$HERE"
i=0
for t in "${targets[@]}"; do
  echo "== building $t"
  # A failure of this target must not remove another that was never attempted.
  rm -f "$FZ/bin/$t" "$FZ/bin/$t.build.json"
  if [ "$t" = mp4_dump ]; then
    # The replay dumper: same parser source, no sanitizer, own scratch path so the two builds do not invalidate each other.
    SCRATCH="$FZ/build-plain"
    swift build -c release --product "$t" --scratch-path "$SCRATCH" --cache-path "${FUZZ_SWIFTPM_CACHE:-$FZ/cache}" -j "$JOBS"
  else
    # Fuzzer + ASan on every Swift module, product package included.
    SCRATCH="$FZ/build"
    swift build -c release --product "$t" --scratch-path "$SCRATCH" --cache-path "${FUZZ_SWIFTPM_CACHE:-$FZ/cache}" \
      -j "$JOBS" -Xswiftc -sanitize=fuzzer,address
  fi
  cp -f "$SCRATCH/release/$t" "$FZ/bin/$t"
  python3 -I "$PROVENANCE" record "$FZ/bin/$t" "$VARIANT" "${SOURCES[$i]}" "$COMPILER"
  i=$((i + 1))
done
ls -l "$FZ/bin"
