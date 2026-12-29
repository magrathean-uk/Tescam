"""The fuzz scripts must not lose files and must not report a check that did not happen."""
import contextlib
import importlib
import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
FUZZ = ROOT / "fuzz"
sys.path.insert(0, str(FUZZ))
try:
    differential = importlib.import_module("differential")
    provenance = importlib.import_module("provenance")
    py_reference = importlib.import_module("py_reference")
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

    def test_the_stored_files_are_the_ones_the_generator_writes(self):
        for folder, group in (("seeds", seedgen.seeds), ("regressions", seedgen.regressions)):
            stored = {p.name: p.read_bytes() for p in (FUZZ / folder / "mp4_telemetry").iterdir()}
            self.assertEqual(stored, group)
        stored = (FUZZ / "expected" / "mp4_telemetry.json").read_text(encoding="utf-8")
        self.assertEqual(stored, seedgen.expected_text())


class ReferenceTests(unittest.TestCase):
    def test_the_reference_gives_the_values_the_clips_were_built_from(self):
        for name, rows in seedgen.expected.items():
            with self.subTest(clip=name):
                data = seedgen.seeds.get(name, seedgen.regressions.get(name))
                frames = py_reference.parse(data)
                self.assertIsNone(differential.compare_expected(frames, seedgen.COLUMNS, rows))


class DifferentialTests(unittest.TestCase):
    def differential(self, corpus, out, answer=None):
        """Runs the script with `answer(path)` in place of the Swift program."""
        def chunk(_dump, files):
            return {str(f): answer(f) for f in files}, None, ""

        dump = Path(out).parent / "mp4_dump"
        dump.write_bytes(b"built")
        dump.chmod(0o755)
        provenance.write_record(dump, "product", provenance.source_digest("mp4_dump", "product"), "test")
        with mock.patch.object(sys, "argv", ["differential.py", str(corpus), "--dump", str(dump), "--out", str(out)]), \
                mock.patch.object(differential, "run_chunk", chunk):
            return run(differential.main)

    def test_a_folder_without_a_readable_file_is_not_a_success(self):
        with tempfile.TemporaryDirectory() as root:
            corpus = Path(root) / "corpus"
            corpus.mkdir()
            self.assertEqual(self.differential(corpus, Path(root) / "out")[0], 2)
            with open(corpus / "large.mp4", "wb") as handle:
                handle.truncate(differential.MAX_FILE + 1)
            status, output = self.differential(corpus, Path(root) / "out")
            self.assertEqual(status, 2)
            self.assertIn("1 file(s) over", output)

    def test_an_error_that_both_parsers_share_is_found_in_a_generated_clip(self):
        def late(path):
            frames = py_reference.parse(Path(path).read_bytes())
            for item in frames:
                time = struct.unpack(">d", int(item["t"], 16).to_bytes(8, "big"))[0] * 1.2
                item["t"] = struct.pack(">d", time).hex()
            return frames

        with tempfile.TemporaryDirectory() as root:
            corpus = Path(root) / "corpus"
            corpus.mkdir()
            data = seedgen.seeds["untimed-5-sei"]
            (corpus / "clip").write_bytes(data)
            self.assertEqual(self.differential(corpus, Path(root) / "a", lambda p: py_reference.parse(data))[0], 0)

            shared = late(corpus / "clip")
            with mock.patch.object(py_reference, "parse", lambda _: shared):
                status, _ = self.differential(corpus, Path(root) / "b", lambda p: shared)
            self.assertEqual(status, 1)
            counts = json.loads((Path(root) / "b" / "summary.json").read_text(encoding="utf-8"))
            self.assertEqual((counts["agree"], counts["wrong-value"]), (1, 1))


# Stands for the compiler: the "binary" it makes prints the parser source that it was built from.
SWIFT = """#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  case "$1" in --product) product="$2" ;; --scratch-path) scratch="$2" ;; esac
  shift
done
[ "${FAIL:-}" != "$product" ] || exit 1
mkdir -p "$scratch/release"
{ echo "#!/bin/sh"; echo "echo '$(cat ../Packages/TescamTelemetry/Sources/TescamTelemetry/TelemetryParser.swift)'"; } \\
  > "$scratch/release/$product"
chmod +x "$scratch/release/$product"
"""


@unittest.skipIf(os.name == "nt", "the fuzz build is a bash script for Linux")
class BuildRecordTests(unittest.TestCase):
    """build.sh, smoke.sh and differential.py in a small copy of the checkout, with a stand-in for the compiler."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name) / "checkout"
        shutil.copytree(FUZZ, self.root / "fuzz", ignore=shutil.ignore_patterns("__pycache__"))
        for patch in (self.root / "fuzz" / "patches").glob("*.patch"):
            patch.unlink()
        self.parser = self.root / "Packages/TescamTelemetry/Sources/TescamTelemetry/TelemetryParser.swift"
        self.parser.parent.mkdir(parents=True)
        self.parser.write_text("old\n")
        (self.root / "Packages/TescamTelemetry/Package.swift").write_text("package\n")
        self.output = Path(folder.name) / "output"
        self.bin = self.output / "bin"
        tools = Path(folder.name) / "tools"
        tools.mkdir()
        for name, text in (("swift", SWIFT), ("swiftc", "#!/bin/sh\necho 'Swift version 6.4.4'\n"),
                           ("taskset", "#!/bin/sh\necho 'stat::number_of_executed_units: 1'\n")):
            (tools / name).write_text(text)
            (tools / name).chmod(0o755)
        self.environment = {**os.environ, "FZ": str(self.output), "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}"}
        for name in ("FUZZ_TARGETS", "FUZZ_STRICT", "FUZZ_APPLY_KNOWN_FIXES", "SMOKE_TARGETS"):
            self.environment.pop(name, None)

    def script(self, *command, **variables):
        return subprocess.run(command, cwd=self.root, env={**self.environment, **variables}, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def build(self, **variables):
        return self.script("bash", "fuzz/build.sh", **variables)

    def refusal(self, target):
        return provenance.check(self.bin / target, self.root)[1]

    def variant(self, target):
        return provenance.check(self.bin / target, self.root)[0]["variant"]

    def replay(self):
        corpus = self.output / "corpus"
        corpus.mkdir(exist_ok=True)
        (corpus / "clip").write_bytes(b"clip")
        return self.script(sys.executable, "-I", "fuzz/differential.py", str(corpus), "--out", str(self.output / "report"))

    def test_a_clean_build_records_every_binary_and_both_readers_take_it(self):
        self.bin.mkdir(parents=True)
        (self.bin / "VARIANT").write_text("patched\n")
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((self.variant("mp4_telemetry"), self.variant("mp4_dump")), ("product", "product"))
        self.assertFalse((self.bin / "VARIANT").exists())
        smoke = self.script("bash", "fuzz/smoke.sh")
        self.assertEqual(smoke.returncode, 0, smoke.stdout)
        self.assertIn("mp4_dump, product build", self.replay().stdout)

    def test_a_subset_build_leaves_the_other_binary_and_its_record_alone(self):
        self.assertEqual(self.build().returncode, 0)
        before = {p.name: p.read_bytes() for p in self.bin.glob("mp4_dump*")}
        (self.root / "fuzz/patches/fix.patch").write_text(
            "--- a/Packages/TescamTelemetry/Sources/TescamTelemetry/TelemetryParser.swift\n"
            "+++ b/Packages/TescamTelemetry/Sources/TescamTelemetry/TelemetryParser.swift\n"
            "@@ -1 +1 @@\n-old\n+fixed\n")
        result = self.build(FUZZ_TARGETS="mp4_telemetry")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual({p.name: p.read_bytes() for p in self.bin.glob("mp4_dump*")}, before)
        self.assertEqual((self.variant("mp4_telemetry"), self.variant("mp4_dump")), ("patched", "product"))
        self.assertIn("fixed", (self.bin / "mp4_telemetry").read_text())
        self.assertEqual(self.parser.read_text(), "old\n")

    def test_after_a_source_change_only_what_was_built_again_is_current(self):
        self.assertEqual(self.build().returncode, 0)
        self.parser.write_text("new\n")
        self.assertIn("other sources", self.refusal("mp4_telemetry"))
        smoke = self.script("bash", "fuzz/smoke.sh")
        self.assertEqual(smoke.returncode, 2, smoke.stdout)
        self.assertEqual(self.build(FUZZ_TARGETS="mp4_telemetry").returncode, 0)
        self.assertIsNone(self.refusal("mp4_telemetry"))
        replay = self.replay()
        self.assertEqual(replay.returncode, 2, replay.stdout)
        self.assertIn("other sources", replay.stdout)
        self.assertFalse((self.output / "report").exists())
        self.assertEqual(self.build(FUZZ_TARGETS="mp4_dump").returncode, 0)
        self.assertIsNone(self.refusal("mp4_dump"))
        self.assertIsNone(self.refusal("mp4_telemetry"))

    def test_a_failed_build_leaves_no_earlier_binary_of_that_target(self):
        self.assertEqual(self.build().returncode, 0)
        self.assertNotEqual(self.build(FAIL="mp4_dump").returncode, 0)
        self.assertIsNone(self.refusal("mp4_telemetry"))
        self.assertEqual(list(self.bin.glob("mp4_dump*")), [])
        replay = self.replay()
        self.assertEqual(replay.returncode, 2, replay.stdout)
        self.assertIn("is missing", replay.stdout)

    def test_a_binary_that_cannot_be_started_is_refused_and_not_reported_as_a_finding(self):
        self.assertEqual(self.build().returncode, 0)
        for target in ("mp4_telemetry", "mp4_dump"):
            (self.bin / target).chmod(0o644)
        for result in (self.script("bash", "fuzz/smoke.sh"), self.replay()):
            self.assertEqual(result.returncode, 2, result.stdout)
            self.assertIn("may not be executed", result.stdout)

    def test_a_binary_that_goes_away_during_the_check_is_refused(self):
        self.assertEqual(self.build().returncode, 0)
        with mock.patch.object(Path, "read_bytes", side_effect=FileNotFoundError):
            self.assertIn("cannot be read", self.refusal("mp4_dump"))

    def test_a_binary_without_its_own_record_is_refused(self):
        self.assertEqual(self.build().returncode, 0)
        (self.bin / "mp4_dump").write_bytes(b"another")
        self.assertIn("not the binary", self.refusal("mp4_dump"))
        for text in ("", "[]", "{}"):
            (self.bin / "mp4_dump.build.json").write_text(text)
            self.assertIn("no readable record", self.refusal("mp4_dump"))


if __name__ == "__main__":
    unittest.main()
