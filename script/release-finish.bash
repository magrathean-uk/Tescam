# Loaded by release.sh after it has set up the project and failure handler.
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
