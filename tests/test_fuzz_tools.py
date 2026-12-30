"""Regenerating the fuzz inputs must leave other files alone."""
import contextlib
import importlib
import io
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


if __name__ == "__main__":
    unittest.main()
