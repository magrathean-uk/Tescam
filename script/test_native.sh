#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s [TEST_SELECTOR]\n' "$0"
  printf '%s\n' 'Default: TescamTests. To run a specific UI test, pass TescamUITests/Class/testMethod.'
  printf '%s\n' 'TescamMobileUITests runs the iPhone and iPad app in two simulators, a phone and a tablet.'
  printf '%s\n' 'Name others with TESCAM_PHONE_SIM and TESCAM_PAD_SIM.'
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
  TescamTests|TescamTests/*|TescamUITests|TescamUITests/*|TescamMobileUITests|TescamMobileUITests/*) ;;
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

  # A build environment of your own, in a folder that Git ignores.
  local local_env="$ROOT/.cache/build-env.sh"
  if [[ -f "$local_env" ]]; then
    printf '%s\n' "$local_env"
  fi
  return 0
}

# The environment script is optional: a clean checkout builds without one.
BUILD_ENV_SCRIPT="$(resolve_build_env)"
if [[ -n "$BUILD_ENV_SCRIPT" ]]; then
  # shellcheck disable=SC1090
  source "$BUILD_ENV_SCRIPT"
fi

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "xcodebuild was not found. Run this script on macOS with Xcode command line tools installed." >&2
  exit 1
fi

# Without a routed location, use build/, which Git ignores.
DERIVED_DATA="${TESCAM_DERIVED_DATA:-${XCODE_DERIVED_DATA_PATH:-$ROOT/build}/Tescam-tests}"

# Optional: cap xcodebuild parallelism, e.g. TESCAM_XCODE_JOBS=4.
JOBS_ARGS=()
if [[ -n "${TESCAM_XCODE_JOBS:-}" ]]; then
  JOBS_ARGS=(-jobs "$TESCAM_XCODE_JOBS")
fi

# Optional: TESCAM_NO_SIGNING=1 builds without the maintainers' signing team, as hosted CI does.
SIGNING_ARGS=()
if [[ "${TESCAM_NO_SIGNING:-0}" == 1 ]]; then
  SIGNING_ARGS=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=)
fi

# The mobile tests run on both devices, one after the other.
SCHEME="Tescam"
DESTINATION_ARGS=(-destination 'platform=macOS')
if [[ "$TEST_SELECTOR" == TescamTests* ]]; then
  export TEST_RUNNER_TESCAM_UNIT_TEST_HOST=1
elif [[ "$TEST_SELECTOR" == TescamMobileUITests* ]]; then
  SCHEME="Tescam iPad"
  DESTINATION_ARGS=(
    -destination "platform=iOS Simulator,name=${TESCAM_PHONE_SIM:-iPhone 17}"
    -destination "platform=iOS Simulator,name=${TESCAM_PAD_SIM:-iPad Pro 11-inch (M5)}"
    -disable-concurrent-destination-testing
  )
fi

xcodebuild \
  -project Tescam.xcodeproj \
  -scheme "$SCHEME" \
  -configuration Debug \
  -derivedDataPath "$DERIVED_DATA" \
  "${DESTINATION_ARGS[@]}" \
  -parallel-testing-enabled NO \
  -maximum-parallel-testing-workers 1 \
  ${JOBS_ARGS[@]+"${JOBS_ARGS[@]}"} \
  "-only-testing:$TEST_SELECTOR" \
  ${SIGNING_ARGS[@]+"${SIGNING_ARGS[@]}"} \
  test
