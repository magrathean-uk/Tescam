"""Check release outcomes offline without invoking the release entry point."""
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPTS = Path(__file__).resolve().parents[1] / "script"

# Only the shell, cat and the local recorder are on PATH. No Git repository,
# account, network client or copy of the release entry point is needed.
HARNESS = """
set -euo pipefail
COMMIT=here VERSION=1 BUILD=2 OUT=out
fail() { echo "$*" >&2; exit 1; }
git() {
  case "$1" in
    rev-parse) [[ -n "$EXISTING" ]] || return 1; echo "$EXISTING" ;;
    tag) echo "$2 $3" >> tags; EXISTING=here ;;
    *) exit 42 ;;
  esac
}
source script/release-finish.bash
finish
"""


@unittest.skipIf(sys.platform == "win32", "The release tools run on a Mac.")
class FinishTests(unittest.TestCase):
    def run_finish(self, status=0, skip=False, existing=""):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            (root / "script").mkdir()
            for name in ("release-finish.bash", "upload-dsyms.sh"):
                shutil.copy(SCRIPTS / name, root / "script" / name)
            for platform in ("mac", "ios"):
                (root / "out" / f"{platform}.xcarchive/dSYMs").mkdir(parents=True)
            (root / "out/commit").write_text("here\n")
            for tool in ("bash", "cat"):
                (root / tool).symlink_to(shutil.which(tool))
            uploader = root / "sentry-cli"
            uploader.write_text('#!/bin/sh\nfor last; do :; done\necho "$last" >> uploads\nexit "$UPLOAD_STATUS"\n')
            uploader.chmod(0o755)
            result = subprocess.run(
                ["bash", "-c", HARNESS], cwd=root, capture_output=True, text=True,
                env=dict(PATH=str(root), HOME=str(root), SENTRY_AUTH_TOKEN="offline",
                         UPLOAD_STATUS=str(status), SKIP_DSYM_UPLOAD=str(int(skip)), EXISTING=existing),
            )
            uploads = (root / "uploads").read_text().splitlines() if (root / "uploads").exists() else []
            return result.returncode, result.stdout + result.stderr, uploads, (root / "tags").exists()

    def test_symbol_outcomes(self):
        for code, skip in ((0, False), (0, True), (1, False), (3, False)):
            with self.subTest(code=code, skip=skip):
                status, output, uploads, tagged = self.run_finish(code, skip)
                self.assertEqual(status, int(code != 0), output)
                self.assertEqual(tagged, code == 0)
                archives = [] if skip else ["mac"] if code else ["mac", "ios"]
                self.assertEqual(uploads, [f"out/{a}.xcarchive/dSYMs" for a in archives])
                self.assertEqual("symbols sent" in output, not skip and code == 0)
                self.assertEqual("created" in output, tagged)
                self.assertEqual("skipped" in output.splitlines()[-1], skip)
                if code:
                    self.assertIn("mac.xcarchive", output)

    def test_existing_tag(self):
        for target in ("here", "elsewhere"):
            with self.subTest(target=target):
                status, output, _, tagged = self.run_finish(existing=target)
                self.assertEqual(status, int(target != "here"), output)
                self.assertFalse(tagged)
                self.assertNotIn("created", output)
                self.assertIn("this commit" if target == "here" else "another commit", output)
                self.assertEqual("git push" in output, target == "here")
