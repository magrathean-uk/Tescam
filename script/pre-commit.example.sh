#!/usr/bin/env bash
#
# Optional pre-commit hook for Tescam.
#
# Runs the fast checks every commit should clear:
#   - the Python unittest suite; without FFmpeg it skips the rendering tests
#     and the hook says so
#   - whitespace damage check on the staged diff
#
# Install (opt-in, never auto-installed):
#
#   cp script/pre-commit.example.sh .git/hooks/pre-commit
#   chmod +x .git/hooks/pre-commit
#
# Skip on a one-off basis with `git commit --no-verify`.
#
# Native macOS tests (xcodebuild + TescamTests) are deliberately NOT
# run by this hook — they take too long for a per-commit gate. Run them
# locally with `script/test_native.sh` before pushing.

set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

# Source the loop's cache-isolation env if it exists. Hook is non-fatal
# when the env is missing — it just falls back to whatever python3 is on
# PATH. The checks below are safe either way.
if [[ -f "$REPO_ROOT/.cache/build-env.sh" ]]; then
  # shellcheck disable=SC1091
  source "$REPO_ROOT/.cache/build-env.sh"
fi
if [[ -f "$REPO_ROOT/.cache/venv/bin/activate" ]]; then
  # shellcheck disable=SC1091
  source "$REPO_ROOT/.cache/venv/bin/activate"
fi

echo "[pre-commit] Python unittest suite..."
PYTHON_BIN="$(command -v python3 || command -v python || true)"
if [[ -z "$PYTHON_BIN" ]]; then
  echo "[pre-commit] python3 not on PATH; skipping unittest run."
else
  if ! "$PYTHON_BIN" -m unittest discover tests > /tmp/tescam-pre-commit.log 2>&1; then
    echo "[pre-commit] FAIL — Python tests failed. Tail of /tmp/tescam-pre-commit.log:" >&2
    tail -20 /tmp/tescam-pre-commit.log >&2
    exit 1
  fi
  tail -3 /tmp/tescam-pre-commit.log
  if ! command -v ffmpeg >/dev/null || ! command -v ffprobe >/dev/null; then
    echo "[pre-commit] NOTE: ffmpeg or ffprobe is missing, so rendering was not tested."
  fi
fi

echo "[pre-commit] git diff --check (whitespace)..."
if ! git diff --cached --check; then
  echo "[pre-commit] FAIL — whitespace damage in the staged diff." >&2
  exit 1
fi

echo "[pre-commit] OK"
