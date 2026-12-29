"""The fuzz scripts must not lose files and must not report a check that did not happen."""
import contextlib
import importlib
import io
import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

FUZZ = Path(__file__).resolve().parent.parent / "fuzz"
sys.path.insert(0, str(FUZZ))
try:
    differential = importlib.import_module("differential")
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
                if rows is not None:
                    self.assertEqual(py_reference.read(data)[1], name not in seedgen.incomplete)


class DifferentialTests(unittest.TestCase):
    def differential(self, corpus, out, answer=None):
        """Runs the script with `answer(path)` in place of the Swift program."""
        def chunk(_dump, files):
            return {str(f): answer(f) for f in files}, None, ""

        with mock.patch.object(sys, "argv", ["differential.py", str(corpus), "--out", str(out)]), \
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


if __name__ == "__main__":
    unittest.main()
