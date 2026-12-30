#!/usr/bin/env bash
# Drive the Tescam iPad app in the iOS Simulator against the sample timeline, or a
# small slice of a footage folder you name, for visual verification of UI changes
# that the macOS test host cannot exercise (the iPad event browser,
# telemetry-unavailable state, map, playback).
#
# The macOS app is sandboxed in the test host so it cannot read an arbitrary
# footage folder; the Simulator can, once footage is copied into the app's data
# container. This script automates boot -> build -> install -> inject -> launch
# and drops a full-resolution screenshot you can open to inspect the result.
#
# Usage:
#   script/ui_sim.sh [screenshot.png]
#
# Env overrides:
#   TESCAM_SIM        simulator device name (default: "iPad Pro 11-inch (M5)")
#   TESCAM_FOOTAGE    folder with SentryClips to slice from. There is no default,
#                     so no recordings are copied unless you name them; without it
#                     the app opens its sample timeline. A folder without usable
#                     clips stops the script
#   TESCAM_UI_TEST_MODE   launch mode of the app: "sample" asks for the sample
#                     timeline (Demo) even when TESCAM_FOOTAGE is set
#   TESCAM_SAMPLE_EVENTS  number of SentryClips event folders to copy (default: 2)
#   TESCAM_SCREENSHOT_SCENE  optional stable scene: 01-overview, 02-playback,
#                              03-cameras, 04-timeline, or 05-export

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SIM="${TESCAM_SIM:-iPad Pro 11-inch (M5)}"
FOOTAGE="${TESCAM_FOOTAGE:-}"
SAMPLE_EVENTS="${TESCAM_SAMPLE_EVENTS:-2}"
SCREENSHOT_SCENE="${TESCAM_SCREENSHOT_SCENE:-}"
SHOT="${1:-/tmp/tescam_sim.png}"
BID="com.magrathean.teslacam"
SCHEME="Tescam iPad"
[[ "$SHOT" == /* ]] || SHOT="$PWD/$SHOT"
if [[ -n "$FOOTAGE" && "$FOOTAGE" != /* ]]; then FOOTAGE="$PWD/$FOOTAGE"; fi
UI_TEST_MODE="${TESCAM_UI_TEST_MODE:-}"

# The app reads the mode without case.
demo_requested() {
  [[ "$(printf '%s' "$UI_TEST_MODE" | tr '[:upper:]' '[:lower:]')" == "sample" ]]
}

# Refuse a non-image destination or invalid event count before starting the build.
[[ "$SHOT" == *.[pP][nN][gG] && ! -d "$SHOT" ]] || { echo "Choose a PNG screenshot path." >&2; exit 1; }
[[ "$SAMPLE_EVENTS" =~ ^[1-9][0-9]*$ ]] || { echo "Choose a positive event count." >&2; exit 1; }
if ! demo_requested && [[ -n "$FOOTAGE" && ! -d "$FOOTAGE/SentryClips" ]]; then
  echo "No SentryClips under $FOOTAGE. Leave TESCAM_FOOTAGE out to open the sample timeline." >&2
  exit 1
fi

# Build env (derived-data path etc.) — same resolution as the native lane.
resolve_build_env() {
  if [[ -n "${TESCAM_BUILD_ENV:-}" && -f "${TESCAM_BUILD_ENV}" ]]; then
    printf '%s\n' "$TESCAM_BUILD_ENV"; return 0
  fi
  if [[ -f "$ROOT/.cache/build-env.sh" ]]; then printf '%s\n' "$ROOT/.cache/build-env.sh"; return 0; fi
  return 1
}

if BUILD_ENV="$(resolve_build_env)"; then
  # shellcheck disable=SC1090
  source "$BUILD_ENV"
fi
DERIVED="${XCODE_DERIVED_DATA_PATH:-$ROOT/.cache/dd}"

echo "==> Booting simulator: $SIM"
xcrun simctl boot "$SIM" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$SIM" -b >/dev/null 2>&1 || true

echo "==> Building iPad target"
xcodebuild -project Tescam.xcodeproj -scheme "$SCHEME" -configuration Debug \
  -derivedDataPath "$DERIVED" \
  -destination "platform=iOS Simulator,name=$SIM" \
  CODE_SIGNING_ALLOWED=NO build >/dev/null

# The exact product of this build: other configurations may have left theirs beside it.
APP="$DERIVED/Build/Products/Debug-iphonesimulator/Tescam.app"
[[ -d "$APP" ]] || { echo "The build left no app at $APP" >&2; exit 1; }

echo "==> Installing $APP"
xcrun simctl install "$SIM" "$APP" >/dev/null
xcrun simctl terminate "$SIM" "$BID" >/dev/null 2>&1 || true
# Launch once so the data container exists.
SIMCTL_CHILD_TESCAM_UI_TEST_MODE=blank xcrun simctl launch "$SIM" "$BID" >/dev/null 2>&1 || true

CONTAINER="$(xcrun simctl get_app_container "$SIM" "$BID" data)"
[[ -n "$CONTAINER" && -d "$CONTAINER/tmp" ]] || { echo "No simulator data container." >&2; exit 1; }
# Each run gets its own slice. Leave earlier samples and the app's documents alone.
DEST="$(mktemp -d "$CONTAINER/tmp/TescamSample.XXXXXXXX")"
if [[ -z "$FOOTAGE" ]]; then
  UI_TEST_MODE="${UI_TEST_MODE:-sample}"
elif ! demo_requested; then
  mkdir "$DEST/SentryClips"
  count=0
  for event in "$FOOTAGE"/SentryClips/*; do
    [[ -d "$event" && ! -L "$event" ]] || continue
    [[ "$count" -lt "$SAMPLE_EVENTS" ]] || break
    cp -R "$event" "$DEST/SentryClips/"
    count=$((count + 1))
  done
  # Reuse the recording rules, including camera aliases and invalid dates.
  python3 - "$DEST" "$SAMPLE_EVENTS" <<'PYTHON'
import sys
from pathlib import Path
from tescam_cli.scanner import scan_source

try:
    scan = scan_source(Path(sys.argv[1]))
except RuntimeError as error:
    sys.exit(f"No recordings in the first {sys.argv[2]} event(s). {error}")
print(f"    clips: {len(scan.clip_files)}")
PYTHON
fi

echo "==> Relaunching with TESCAM_DEBUG_SOURCE=$DEST"
xcrun simctl terminate "$SIM" "$BID" >/dev/null 2>&1 || true
SIMCTL_CHILD_TESCAM_DEBUG_SOURCE="$DEST" \
SIMCTL_CHILD_TESCAM_UI_TEST_MODE="$UI_TEST_MODE" \
SIMCTL_CHILD_TESCAM_SCREENSHOT_SCENE="$SCREENSHOT_SCENE" \
  xcrun simctl launch "$SIM" "$BID" >/dev/null
sleep 6

# A failed capture must leave an earlier picture intact.
CAPTURE="$(mktemp -d "$SHOT.XXXXXXXX")"
trap 'rm -f "$CAPTURE/shot.png"; rmdir "$CAPTURE"' EXIT
if ! xcrun simctl io "$SIM" screenshot "$CAPTURE/shot.png" || [[ ! -s "$CAPTURE/shot.png" ]]; then
  echo "No screenshot was taken." >&2
  exit 1
fi
mv -f "$CAPTURE/shot.png" "$SHOT"
echo "==> Screenshot: $SHOT"
echo "    Open Simulator.app to drive the UI."
