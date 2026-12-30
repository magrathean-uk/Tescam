"""Regenerating the inputs or rebuilding a tool must leave other files alone."""
import contextlib
import importlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

FUZZ = Path(__file__).resolve().parent.parent / "fuzz"
sys.path.insert(0, str(FUZZ))
try:
    seedgen = importlib.import_module("seedgen")
finally:
    sys.path.remove(str(FUZZ))


def run(main, *args):
    """(exit status, everything printed)."""
    output = io.StringIO()
    with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
        return main(*args), output.getvalue()


class SeedGeneratorTests(unittest.TestCase):
    def test_a_folder_with_other_files_is_refused_before_anything_is_written(self):
        with tempfile.TemporaryDirectory() as root:
            corpus = Path(root) / "corpus"
            corpus.mkdir()
            (corpus / "grown-by-a-campaign").write_bytes(b"keep")
            seeds = Path(root) / "seeds"

            status, output = run(seedgen.main, ["--seeds", str(seeds), "--regressions", str(corpus)])

            self.assertEqual(status, 2)
            self.assertIn("grown-by-a-campaign", output)
            self.assertEqual([p.name for p in corpus.iterdir()], ["grown-by-a-campaign"])
            self.assertFalse(seeds.exists())

    def test_a_generated_folder_is_written_again_and_no_other_folder_is_touched(self):
        with tempfile.TemporaryDirectory() as root:
            seeds = Path(root) / "a" / "seeds"
            self.assertEqual(run(seedgen.main, ["--seeds", str(seeds)])[0], 0)
            (seeds / "timed-1-frame").write_bytes(b"stale")
            self.assertEqual(run(seedgen.main, ["--seeds", str(seeds)])[0], 0)
            self.assertEqual((seeds / "timed-1-frame").read_bytes(), seedgen.seeds["timed-1-frame"])
            self.assertEqual([p.name for p in Path(root).rglob("*") if p.is_dir()], ["a", "seeds"])


@unittest.skipIf(os.name == "nt", "The build script uses Bash.")
class BuildOutputTests(unittest.TestCase):
    def test_a_failed_or_invalid_build_keeps_unrelated_files(self):
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root)
            output = directory / "bin"
            output.mkdir()
            # Copy just the build and record scripts. No installer is available.
            scripts = directory / "fuzz"
            scripts.mkdir()
            for name in ("build.sh", "provenance.py", "Package.swift"):
                (scripts / name).write_bytes((FUZZ / name).read_bytes())
            package = directory / "Packages" / "TescamTelemetry"
            package.mkdir(parents=True)
            (package / "Package.swift").write_bytes(b"package")
            # The compiler stops at the first product. No installation or build takes place.
            for name, body in [("swiftc", "echo 'Swift version 6.4.4'"), ("swift", "exit 1")]:
                tool = directory / name
                tool.write_text(f"#!/bin/sh\n{body}\n")
                tool.chmod(0o755)
            env = dict(os.environ, FZ=root, PATH=root + os.pathsep + os.environ["PATH"], FUZZ_STRICT="1",
                       FUZZ_SWIFT_ROOT=str(directory / "empty"))
            protected = [directory / "keep", output / "mp4_dump", output / "mp4_dump.build.json"]
            for file in protected:
                file.write_bytes(b"previous")
            for targets in ("mp4_telemetry ../keep", "mp4_telemetry mp4_dump"):
                with self.subTest(targets=targets):
                    attempted = output / "mp4_telemetry"
                    attempted.write_bytes(b"previous")
                    result = subprocess.run(["bash", str(scripts / "build.sh")], capture_output=True,
                                            env=dict(env, FUZZ_TARGETS=targets))
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(attempted.exists(), "../keep" in targets)
                    for file in protected:
                        self.assertEqual(file.read_bytes(), b"previous")


if __name__ == "__main__":
    unittest.main()
