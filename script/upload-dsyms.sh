#!/bin/bash
# Uploads an archive's dSYMs, with sources, to GlitchTip so crash frames symbolicate.
# Usage: upload-dsyms.sh <glitchtip-project> <path/to/App.xcarchive>
# Token: SENTRY_AUTH_TOKEN, else `op-cached "$SENTRY_TOKEN_REF"` (a 1Password reference set by the caller).
# Set SKIP_DSYM_UPLOAD=1 to skip on purpose.
# Exit status: 0 the symbols were sent, 3 skipped on purpose, anything else a failure.
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: $0 <project> <archive>" >&2; exit 2; }
project=$1 archive=$2
if [ "${SKIP_DSYM_UPLOAD:-0}" = 1 ]; then
  echo "dSYM upload skipped (SKIP_DSYM_UPLOAD=1)" >&2
  exit 3
fi
[ -d "$archive/dSYMs" ] || { echo "no dSYMs in $archive" >&2; exit 1; }
if [ -z "${SENTRY_AUTH_TOKEN:-}" ]; then
  [ -n "${SENTRY_TOKEN_REF:-}" ] || { echo "set SENTRY_AUTH_TOKEN or SENTRY_TOKEN_REF" >&2; exit 1; }
  command -v op-cached >/dev/null || { echo "op-cached not on PATH" >&2; exit 1; }
  SENTRY_AUTH_TOKEN=$(op-cached "$SENTRY_TOKEN_REF") || exit 1
  export SENTRY_AUTH_TOKEN
fi
export SENTRY_URL=${SENTRY_URL:-https://crash.magrathean.uk}
export SENTRY_ORG=${SENTRY_ORG:-magrathean} SENTRY_PROJECT=$project
if command -v sentry-cli >/dev/null; then
  sentry-cli debug-files upload --org "$SENTRY_ORG" --project "$project" --include-sources --wait "$archive/dSYMs" || exit 1
else
  sentry debug-files upload --include-sources --wait "$archive/dSYMs" || exit 1
fi
