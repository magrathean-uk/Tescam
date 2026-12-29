"""What script/release.sh finish says must be what it did. Nothing here reaches the network."""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent / "script"
VERSION, BUILD = "2030.1.2", "34"

# Stands in for sentry-cli: records the call, then answers with the status the test asks for.
UPLOADER = """#!/bin/sh
for last; do :; done
echo "$last" >> "$UPLOAD_LOG"
exit "${UPLOAD_STATUS:-0}"
"""


@unittest.skipIf(sys.platform == "win32", "the release script runs on a Mac")
class FinishTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name).resolve()
        self.repo = root / "repo"
        self.log = root / "uploads"
        tools = root / "bin"
        for path in (self.repo / "script", self.repo / "Tescam.xcodeproj", tools, root / "home"):
            path.mkdir(parents=True)
        for name in ("release.sh", "upload-dsyms.sh"):
            shutil.copy(SCRIPTS / name, self.repo / "script" / name)
        (self.repo / "Tescam.xcodeproj" / "project.pbxproj").write_text(
            f"\t\tMARKETING_VERSION = {VERSION};\n\t\tCURRENT_PROJECT_VERSION = {BUILD};\n"
        )
        (tools / "sentry-cli").write_text(UPLOADER)
        (tools / "sentry-cli").chmod(0o755)

        # Neither the settings nor the token of the person who runs the tests may take part.
        dropped = ("GIT_", "SENTRY_", "SKIP_DSYM_UPLOAD", "UPLOAD_")
        self.env = {key: value for key, value in os.environ.items() if not key.startswith(dropped)}
        self.env.update(
            PATH=f"{tools}{os.pathsep}{os.environ['PATH']}",
            HOME=str(root / "home"),
            GIT_CONFIG_GLOBAL=os.devnull,
            GIT_CONFIG_NOSYSTEM="1",
            GIT_AUTHOR_NAME="Test", GIT_AUTHOR_EMAIL="test@example.invalid",
            GIT_COMMITTER_NAME="Test", GIT_COMMITTER_EMAIL="test@example.invalid",
            SENTRY_AUTH_TOKEN="not-a-token",
            UPLOAD_LOG=str(self.log),
        )
        self.git("init", "--quiet")
        self.git("add", ".")
        self.git("commit", "--quiet", "-m", "Release")
        self.commit = self.git("rev-parse", "HEAD")

        self.out = self.repo / "build" / "release" / f"{VERSION}-{BUILD}"
        for app in ("mac", "ios"):
            (self.out / f"{app}.xcarchive" / "dSYMs").mkdir(parents=True)
        (self.out / "commit").write_text(self.commit + "\n")

    def git(self, *args):
        return subprocess.run(
            ["git", *args], cwd=self.repo, env=self.env, check=True, capture_output=True, text=True
        ).stdout.strip()

    def finish(self, **env):
        """(exit status, everything printed)."""
        done = subprocess.run(
            ["bash", str(self.repo / "script" / "release.sh"), "finish"],
            env={**self.env, **env}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        return done.returncode, done.stdout

    def uploads(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def tagged_commit(self):
        return self.git("rev-parse", f"refs/tags/{VERSION}^{{commit}}")

    def test_sent_symbols_and_a_new_tag(self):
        status, output = self.finish()

        self.assertEqual(status, 0, output)
        self.assertEqual(self.uploads(), [str(self.out / f"{app}.xcarchive" / "dSYMs") for app in ("mac", "ios")])
        self.assertIn(f"release: symbols sent, tag {VERSION} created.", output)
        self.assertEqual(self.tagged_commit(), self.commit)

    def test_skipped_symbols_are_not_called_sent(self):
        status, output = self.finish(SKIP_DSYM_UPLOAD="1")

        self.assertEqual(status, 0, output)
        self.assertEqual(self.uploads(), [])
        self.assertNotIn("symbols sent", output)
        self.assertIn(f"release: symbols NOT sent (skipped), tag {VERSION} created.", output)
        self.assertEqual(self.tagged_commit(), self.commit)

    def test_a_failed_upload_stops_before_the_tag(self):
        # 3 is how the helper reports a skip; an uploader that fails with it was not skipped.
        for upload_status in ("1", "3"):
            with self.subTest(upload_status=upload_status):
                self.log.unlink(missing_ok=True)
                status, output = self.finish(UPLOAD_STATUS=upload_status)

                self.assertEqual(status, 1, output)
                self.assertEqual(len(self.uploads()), 1)
                self.assertNotIn("symbols sent", output)
                self.assertNotIn("skipped", output)
                self.assertIn("the symbols of mac.xcarchive were not sent", output)
                self.assertEqual(self.git("tag", "--list"), "")

    def test_a_tag_that_already_names_the_commit_is_not_called_created(self):
        self.git("tag", "-a", VERSION, "-m", "Made earlier")
        before = self.git("rev-parse", f"refs/tags/{VERSION}")

        status, output = self.finish()

        self.assertEqual(status, 0, output)
        self.assertNotIn("created", output)
        self.assertIn(f"release: symbols sent, tag {VERSION} already names this commit.", output)
        self.assertEqual(self.git("rev-parse", f"refs/tags/{VERSION}"), before)

    def test_a_tag_on_another_commit_fails_and_stays(self):
        other = self.git("commit-tree", "-m", "Other", "HEAD^{tree}")
        self.git("tag", "-a", VERSION, "-m", "Made earlier", other)

        status, output = self.finish()

        self.assertEqual(status, 1, output)
        self.assertIn(f"the tag {VERSION} already names another commit", output)
        self.assertNotIn("Publish it with", output)
        self.assertEqual(self.tagged_commit(), other)


if __name__ == "__main__":
    unittest.main()
