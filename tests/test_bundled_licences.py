"""The licence texts shipped inside the app are the ones the repository records."""
from __future__ import annotations

import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
NOTICES = REPO_ROOT / "docs" / "legal" / "third-party-notices.md"
BUNDLED = REPO_ROOT / "Tescam" / "Resources" / "LICENSES.md"


class BundledLicenceTests(unittest.TestCase):
    def test_app_carries_the_recorded_sentry_cocoa_texts_in_full(self):
        notices = NOTICES.read_text(encoding="utf-8")
        bundled = BUNDLED.read_text(encoding="utf-8")
        recorded = notices.split("### sentry-cocoa LICENSE.md\n", 1)[1]
        parts = recorded.split("\n### sentry-cocoa THIRD_PARTY_NOTICES.md\n")
        self.assertEqual(len(parts), 2)
        for part in parts:
            # Each text stands in one outer block; the second has blocks of its own inside.
            text = part[part.index("```text\n") + len("```text\n"):part.rindex("\n```")]
            self.assertGreater(len(text), 1000)
            self.assertIn(text, bundled)


if __name__ == "__main__":
    unittest.main()
