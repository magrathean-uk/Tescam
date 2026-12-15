#!/usr/bin/env bash
# Builds the Tescam fuzz targets with -sanitize=fuzzer,address and copies the binaries to $FZ/bin/<target>.
# Run from anywhere inside the synced source tree: on hm-build-2 through hostman-run (x86_64), or inside the
# swift:6.4.3-noble container on AIRR (aarch64; see fuzz/Containerfile). Idempotent.
#
#   FZ                 output root        (default /work/fuzz-tescam)
#   FUZZ_SWIFT_ROOT    toolchain install  (default /work/fuzz-swift-toolchain, read-only reuse if 6.x is already there)
#   SWIFT_VERSION      release to install when no suitable swiftc is on PATH (default 6.4.3)
#   HOSTMAN_JOBS       parallelism hint, halved here (default 8)
#   FUZZ_TARGETS       space separated subset to build (default: all)
#   FUZZ_SWIFTPM_CACHE SwiftPM cache dir (default $FZ/cache)
# Also builds mp4_dump (plain build, no sanitizer runtime) for fuzz/differential.py into $FZ/bin/mp4_dump.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FZ="${FZ:-/work/fuzz-tescam}"
JOBS=$(( ${HOSTMAN_JOBS:-8} / 2 ))
[ "$JOBS" -ge 1 ] || JOBS=1
TARGETS="${FUZZ_TARGETS:-mp4_telemetry}"
ROOT="${FUZZ_SWIFT_ROOT:-/work/fuzz-swift-toolchain}"

# --- toolchain: a Swift 6.x already on PATH (container), else the shared swift.org install (installed only if missing) ---
have_swift6() { command -v swiftc >/dev/null 2>&1 && swiftc --version 2>&1 | grep -Eq 'Swift version 6\.[2-9]'; }
if ! have_swift6; then
  if [ -x "$ROOT/current/usr/bin/swiftc" ]; then
    echo "using the existing toolchain in $ROOT/current (read-only)"
  else
    FUZZ_SWIFT_ROOT="$ROOT" bash "$HERE/install-toolchain.sh"
  fi
  export PATH="$ROOT/current/usr/bin:$PATH"
  if [ -d "$ROOT/deps/usr/lib" ]; then
    export LD_LIBRARY_PATH="$ROOT/deps/usr/lib/$(uname -m)-linux-gnu:${LD_LIBRARY_PATH:-}"
  fi
fi
swiftc --version | head -1

mkdir -p "$FZ/bin" "$FZ/build" "$FZ/cache" "$FZ/tmp"
export TMPDIR="${TMPDIR:-$FZ/tmp}"

# Known product bugs (fuzz/README.md, "Known findings"): by default the fuzz build uses a patched COPY of the product
# package (fuzz/patches/*.patch, `git apply`, no repository needed) so the campaign does not burn its cores re-finding
# crashes that are already written up (guard on by default, KNOWN-CRASHES.md). FUZZ_STRICT=1 or FUZZ_APPLY_KNOWN_FIXES=0 builds the product source exactly as it is.
# The checkout is never modified. $FZ/bin/VARIANT records which one was built.
VARIANT=product
if [ "${FUZZ_STRICT:-0}" != 1 ] && [ "${FUZZ_APPLY_KNOWN_FIXES:-1}" = 1 ] && compgen -G "$HERE/patches/*.patch" >/dev/null; then
  PATCHED="$FZ/patched-src"
  rm -rf "$PATCHED"; mkdir -p "$PATCHED"
  cp -R "$HERE/../Packages" "$PATCHED/Packages"
  cp -R "$HERE" "$PATCHED/fuzz"
  for p in "$HERE"/patches/*.patch; do
    echo "applying $(basename "$p")"
    (cd "$PATCHED" && git apply --whitespace=nowarn "$p")
  done
  HERE="$PATCHED/fuzz"
  VARIANT=patched
fi
echo "variant: $VARIANT"
echo "$VARIANT" > "$FZ/bin/VARIANT"

cd "$HERE"
# Fuzzer + ASan on every Swift module, product package included.
SANITIZE=(-Xswiftc -sanitize=fuzzer,address)
for t in $TARGETS; do
  echo "== building $t"
  swift build -c release --product "$t" --scratch-path "$FZ/build" --cache-path "${FUZZ_SWIFTPM_CACHE:-$FZ/cache}" \
    -j "$JOBS" "${SANITIZE[@]}"
  cp -f "$FZ/build/release/$t" "$FZ/bin/$t"
done

# The replay dumper: same parser source, no sanitizer, own scratch path so the two builds do not invalidate each other.
if [ -z "${FUZZ_TARGETS:-}" ] || grep -qw mp4_dump <<<"$FUZZ_TARGETS"; then
  echo "== building mp4_dump"
  swift build -c release --product mp4_dump --scratch-path "$FZ/build-plain" --cache-path "${FUZZ_SWIFTPM_CACHE:-$FZ/cache}" -j "$JOBS"
  cp -f "$FZ/build-plain/release/mp4_dump" "$FZ/bin/mp4_dump"
fi
ls -l "$FZ/bin"
