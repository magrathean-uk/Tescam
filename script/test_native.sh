#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s [TEST_SELECTOR]\n' "$0"
  printf '%s\n' 'Default: TescamTests. To run a specific UI test, pass TescamUITests/Class/testMethod.'
}

if (( $# > 1 )); then
  usage >&2
  exit 2
fi

TEST_SELECTOR="${1-TescamTests}"
case "$TEST_SELECTOR" in
  -h|--help)
    usage
    exit 0
    ;;
  TescamTests|TescamTests/*|TescamUITests|TescamUITests/*) ;;
  *)
    usage >&2
    exit 2
    ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

cd "$ROOT"

resolve_build_env() {
  if [[ -n "${TESCAM_BUILD_ENV:-}" ]]; then
    if [[ -f "$TESCAM_BUILD_ENV" ]]; then
      printf '%s\n' "$TESCAM_BUILD_ENV"
      return 0
    fi
    echo "TESCAM_BUILD_ENV is set but does not exist: $TESCAM_BUILD_ENV" >&2
    return 1
  fi

  local default_env="${BOLYKI_SOURCE_ROOT:-$HOME/dev/source}/build-env.sh"
  if [[ -f "$default_env" ]]; then
    printf '%s\n' "$default_env"
    return 0
  fi

  local installed_env="$HOME/dev/machine/bin/build-env.sh"
  if [[ -f "$installed_env" ]]; then
    printf '%s\n' "$installed_env"
    return 0
  fi

  cat >&2 <<EOM
Missing build environment script.
Set TESCAM_BUILD_ENV to a valid build-env.sh. Checked $default_env and $installed_env.
EOM
  return 1
}

BUILD_ENV_SCRIPT="$(resolve_build_env)"
# shellcheck disable=SC1090
source "$BUILD_ENV_SCRIPT"

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "xcodebuild was not found. Run this script on macOS with Xcode command line tools installed." >&2
  exit 1
fi

if [[ -z "${TESCAM_DERIVED_DATA:-}" && -z "${XCODE_DERIVED_DATA_PATH:-}" ]]; then
  echo "XCODE_DERIVED_DATA_PATH is not set. Load the routed environment (source ~/dev/machine/env.zsh) or point TESCAM_BUILD_ENV at a build-env.sh that sets it." >&2
  exit 1
fi

DERIVED_DATA="${TESCAM_DERIVED_DATA:-$XCODE_DERIVED_DATA_PATH/Tescam-tests}"

# Optional: cap xcodebuild parallelism, e.g. TESCAM_XCODE_JOBS=4.
JOBS_ARGS=()
if [[ -n "${TESCAM_XCODE_JOBS:-}" ]]; then
  JOBS_ARGS=(-jobs "$TESCAM_XCODE_JOBS")
fi

xcodebuild \
  -project Tescam.xcodeproj \
  -scheme Tescam \
  -configuration Debug \
  -derivedDataPath "$DERIVED_DATA" \
  -destination 'platform=macOS' \
  -parallel-testing-enabled NO \
  -maximum-parallel-testing-workers 1 \
  ${JOBS_ARGS[@]+"${JOBS_ARGS[@]}"} \
  "-only-testing:$TEST_SELECTOR" \
  test
