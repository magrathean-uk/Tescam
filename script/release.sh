#!/usr/bin/env bash
# Prepares a release of the Mac app and the iPhone and iPad app. It never uploads a
# build to App Store Connect, submits one or pushes a tag: those stay separate,
# approved steps. The order is in docs/development/runbook.md under "Releases".
#
# Usage:
#   script/release.sh check     stop unless this commit may be released
#   script/release.sh archive   check, then archive and export both apps
#   script/release.sh finish    after the upload: send the crash symbols, create the tag locally
#
# Env overrides:
#   TESCAM_RELEASE_XCODE   Xcode version the release is built with (default below)
#   ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER_ID   App Store Connect API key for signing;
#                          without them Xcode uses the account it is signed in to
#   SENTRY_AUTH_TOKEN      for the symbols, see script/upload-dsyms.sh
set -euo pipefail

RELEASE_XCODE="${TESCAM_RELEASE_XCODE:-27.3}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
PROJECT="Tescam.xcodeproj/project.pbxproj"
RESOLVED="Tescam.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

fail() { echo "release: $*" >&2; exit 1; }

# The one value that every target gives for a build setting.
setting() {
  local values
  values="$(sed -n "s/^[[:space:]]*$1 = \(.*\);\$/\1/p" "$PROJECT" | sort -u)"
  [[ -n "$values" && "$values" != *$'\n'* ]] || fail "the targets do not agree on $1"
  printf '%s\n' "$values"
}

package_versions() { grep -E '"(identity|version|revision)"' "$1"; }

require_green() {
  local state
  state="$(gh run list --workflow "$1" --commit "$COMMIT" --branch main --event push --limit 1 \
    --json status,conclusion --jq '.[0] | "\(.status) \(.conclusion)"')"
  [[ "$state" == "completed success" ]] || fail "$1 is not green on main for $COMMIT: ${state:-no run}"
}

check() {
  local tool installed
  for tool in git gh xcodebuild; do
    command -v "$tool" >/dev/null || fail "$tool is not on PATH"
  done
  [[ -z "$(git status --porcelain)" ]] || fail "the working tree is not clean"
  git fetch --quiet --tags origin main
  git merge-base --is-ancestor HEAD origin/main || fail "$COMMIT is not on main"
  grep -qxF "## $VERSION (build $BUILD)" CHANGELOG.md || fail "CHANGELOG.md has no heading \"## $VERSION (build $BUILD)\""
  git ls-files --error-unmatch "$RESOLVED" >/dev/null 2>&1 || fail "$RESOLVED is not in Git, so the package versions are not recorded"
  if git rev-parse --quiet --verify "refs/tags/$VERSION" >/dev/null; then
    [[ "$(git rev-parse "refs/tags/$VERSION^{commit}")" == "$COMMIT" ]] || fail "the tag $VERSION already names another commit"
  fi
  require_green native-tests.yml
  require_green python-tests.yml
  installed="$(xcodebuild -version | sed -n 's/^Xcode //p')"
  [[ "$installed" == "$RELEASE_XCODE" ]] || fail "Xcode $installed is selected, releases are built with $RELEASE_XCODE"
  echo "release: $VERSION (build $BUILD) at $COMMIT may be released"
}

archive_app() {
  local scheme="$1" platform="$2" name="$3" key=() app_version
  if [[ -n "${ASC_KEY_PATH:-}" ]]; then
    key=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
  fi
  xcodebuild archive -project Tescam.xcodeproj -scheme "$scheme" -configuration Release \
    -destination "generic/platform=$platform" -derivedDataPath "$OUT/DerivedData" \
    -archivePath "$OUT/$name.xcarchive" -allowProvisioningUpdates ${key[@]+"${key[@]}"}
  app_version="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleShortVersionString' \
    -c 'Print :ApplicationProperties:CFBundleVersion' "$OUT/$name.xcarchive/Info.plist" | tr '\n' ' ')"
  [[ "$app_version" == "$VERSION $BUILD " ]] || fail "$name.xcarchive holds version $app_version"
  xcodebuild -exportArchive -archivePath "$OUT/$name.xcarchive" -exportPath "$OUT/$name" \
    -exportOptionsPlist script/ExportOptions.plist -allowProvisioningUpdates ${key[@]+"${key[@]}"}
}

archive() {
  local recorded
  check
  [[ ! -e "$OUT" ]] || fail "$OUT exists; move it away first"
  recorded="$(package_versions "$RESOLVED")"
  # App Store Connect refuses a Mac package whose files only root can read (error 90255).
  umask 022
  mkdir -p "$OUT"
  archive_app "Tescam" macOS mac
  archive_app "Tescam iPad" iOS ios
  [[ "$(package_versions "$RESOLVED")" == "$recorded" ]] || fail "Xcode used other package versions than $RESOLVED records"
  printf '%s\n' "$COMMIT" > "$OUT/commit"
  echo "release: ready to upload from $OUT/mac and $OUT/ios"
}

# Sends the symbols of one archive. A skip is remembered, so that finish can say so.
send_symbols() {
  local status=0
  script/upload-dsyms.sh tescam "$OUT/$1.xcarchive" || status=$?
  case "$status" in
    0) ;;
    3) symbols="symbols NOT sent (skipped)" ;;
    *) fail "the symbols of $1.xcarchive were not sent" ;;
  esac
}

finish() {
  local symbols="symbols sent" tag="already names this commit"
  [[ -f "$OUT/commit" ]] || fail "$OUT holds no complete archive"
  [[ "$(cat "$OUT/commit")" == "$COMMIT" ]] || fail "$OUT was archived from another commit than $COMMIT"
  send_symbols mac
  send_symbols ios
  if ! git rev-parse --quiet --verify "refs/tags/$VERSION" >/dev/null; then
    git tag -a "$VERSION" -m "Tescam $VERSION (build $BUILD)" "$COMMIT"
    tag="created"
  fi
  [[ "$(git rev-parse "refs/tags/$VERSION^{commit}")" == "$COMMIT" ]] || fail "the tag $VERSION already names another commit"
  echo "release: $symbols, tag $VERSION $tag. Publish it with: git push origin refs/tags/$VERSION"
}

COMMIT="$(git rev-parse HEAD)"
VERSION="$(setting MARKETING_VERSION)"
BUILD="$(setting CURRENT_PROJECT_VERSION)"
# build/ is ignored by Git.
OUT="$ROOT/build/release/$VERSION-$BUILD"

case "${1:-}" in
  check|archive|finish) "$1" ;;
  *) sed -n '6,9p' "$0" >&2; exit 2 ;;
esac
