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
UI_TEST_MODE="${TESCAM_UI_TEST_MODE:-}"

# The app reads the mode without case.
demo_requested() {
  [[ "$(printf '%s' "$UI_TEST_MODE" | tr '[:upper:]' '[:lower:]')" == "sample" ]]
}

# Said before the build, which takes minutes.
if [[ -n "$FOOTAGE" && ! -d "$FOOTAGE/SentryClips" ]] && ! demo_requested; then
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
xcrun simctl launch "$SIM" "$BID" >/dev/null 2>&1 || true

CONTAINER="$(xcrun simctl get_app_container "$SIM" "$BID" data)"
DEST="$CONTAINER/Documents/TescamSample"

rm -rf "$DEST"; mkdir -p "$DEST/SentryClips"
if [[ -z "$FOOTAGE" ]]; then
  echo "==> No TESCAM_FOOTAGE named, nothing is copied"
elif [[ -d "$FOOTAGE/SentryClips" ]]; then
  echo "==> Slicing $SAMPLE_EVENTS event(s) from $FOOTAGE into the container"
  ls "$FOOTAGE/SentryClips" | head -"$SAMPLE_EVENTS" | while read -r ev; do
    cp -R "$FOOTAGE/SentryClips/$ev" "$DEST/SentryClips/"
  done
else
  echo "No SentryClips under $FOOTAGE, nothing is copied." >&2
fi
# The names that the app's indexer reads as recordings (see `regex` in Tescam/Indexer.swift):
# a time and a camera, MP4 or MOV in any case, and nothing hidden.
CLIP_NAME='/[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}-[a-z0-9_-]+\.(mp4|mov)$'
# grep also prints the count when it is 0, but then ends with an error.
CLIP_COUNT="$(find "$DEST" -name '.*' -prune -o -type f -print | grep -Eic "$CLIP_NAME" || true)"
echo "    clips: $CLIP_COUNT  event.json: $(find "$DEST" -name 'event.json' | wc -l | tr -d ' ')"

if [[ -z "$FOOTAGE" && -z "$UI_TEST_MODE" ]]; then
  UI_TEST_MODE="sample"
  echo "    using the deterministic sample timeline because no footage was named"
elif [[ -n "$FOOTAGE" && "$CLIP_COUNT" == "0" ]] && ! demo_requested; then
  echo "No recordings in the first $SAMPLE_EVENTS event(s) under $FOOTAGE/SentryClips." >&2
  exit 1
fi

echo "==> Relaunching with TESCAM_DEBUG_SOURCE=$DEST"
xcrun simctl terminate "$SIM" "$BID" >/dev/null 2>&1 || true
SIMCTL_CHILD_TESCAM_DEBUG_SOURCE="$DEST" \
SIMCTL_CHILD_TESCAM_UI_TEST_MODE="$UI_TEST_MODE" \
SIMCTL_CHILD_TESCAM_SCREENSHOT_SCENE="$SCREENSHOT_SCENE" \
  xcrun simctl launch "$SIM" "$BID" >/dev/null
sleep 6

# Remove the picture of an earlier run, so that a failed capture cannot pass for a new one.
rm -f "$SHOT"
if ! xcrun simctl io "$SIM" screenshot "$SHOT" || [[ ! -s "$SHOT" ]]; then
  echo "No screenshot was taken." >&2
  exit 1
fi
echo "==> Screenshot: $SHOT"
echo "    Open Simulator.app to drive the UI."
