"""Check command execution, logging, sandbox grants and document registration."""
from __future__ import annotations

import re
import unittest
import plistlib
from pathlib import Path
from typing import Iterable

REPO_ROOT = Path(__file__).resolve().parent.parent
SHIPPING_ROOT = REPO_ROOT / "tescam_cli"
SWIFT_SHIPPING_ROOT = REPO_ROOT / "Tescam"
XCODE_PROJECT_FILE = REPO_ROOT / "Tescam.xcodeproj" / "project.pbxproj"
IPAD_INFO_PLIST = SWIFT_SHIPPING_ROOT / "Tescam_iPad_Info.plist"
MAC_ENTITLEMENTS = SWIFT_SHIPPING_ROOT / "Tescam.entitlements"


def _shipping_python_files() -> Iterable[Path]:
    """Every .py file under tescam_cli/, recursively."""
    yield from sorted(SHIPPING_ROOT.rglob("*.py"))


def _shipping_swift_files() -> Iterable[Path]:
    """Every .swift file under Tescam/ (excluding the iPad
    target's resources and any nested generated content). Plain
    rglob is fine — Tescam/ does not nest derived data; the
    cache isolation work parks build state under .cache/.
    """
    yield from sorted(SWIFT_SHIPPING_ROOT.rglob("*.swift"))


def _grep_lines(pattern: re.Pattern[str], paths: Iterable[Path]) -> list[tuple[Path, int, str]]:
    hits: list[tuple[Path, int, str]] = []
    sources = list(paths)
    if not sources:
        raise AssertionError("No shipping sources found")
    for path in sources:
        text = path.read_text(encoding="utf-8")
        for index, line in enumerate(text.splitlines(), start=1):
            if pattern.search(line):
                hits.append((path, index, line.rstrip()))
    return hits


def _format_hits(hits: list[tuple[Path, int, str]]) -> str:
    return "\n".join(f"  {path.relative_to(REPO_ROOT)}:{line}: {body}" for path, line, body in hits)


class ForbiddenPatternTests(unittest.TestCase):
    def test_the_cli_never_passes_input_to_a_shell_or_evaluates_text(self):
        # Paths may contain shell metacharacters. Execute argument lists directly.
        for pattern in (r"\bshell\s*=\s*True\b", r"\bos\.system\(", r"(?<![A-Za-z_])(?:eval|exec)\("):
            with self.subTest(pattern=pattern):
                hits = _grep_lines(re.compile(pattern), _shipping_python_files())
                self.assertEqual(hits, [], _format_hits(hits))


class SwiftForbiddenPatternTests(unittest.TestCase):
    """Patterns that must never appear in shipping Swift source under
    ``Tescam/``.

    If a pattern legitimately needs to come back, update the rule in
    the same commit and explain why in the commit message.
    """

    def test_swift_never_prints_or_logs_without_redaction(self):
        # Justification: diagnostics go through DebugLogSink, which marks
        # every message as private. print and NSLog have no redaction, so a
        # path or a file name in them would reach the system log. The one
        # line allowed is the timing line, which carries the fixed name of a
        # step and a duration.
        pattern = re.compile(r"\b(?:print|debugPrint|dump|NSLog)\(")
        allowed = 'NSLog("[perf] %@ took %@", name, String(describing: elapsed))'
        hits = [hit for hit in _grep_lines(pattern, _shipping_swift_files()) if hit[2].strip() != allowed]
        self.assertEqual(
            hits,
            [],
            f"use DebugLogSink instead of printing or NSLog in shipping Swift source:\n{_format_hits(hits)}",
        )

    def test_app_source_never_names_the_crash_library(self):
        # Justification: the app does send crash reports and usage counts, but
        # only through the MagratheanTelemetry and MagratheanStats packages,
        # which carry the redaction and the remote switch. This check forbids
        # the name of the crash library in the app's own source and nothing more.
        # The dashcam folder SentryClips is not a match.
        pattern = re.compile(r"\bSentry(?:SDK)?\b")
        hits = _grep_lines(pattern, _shipping_swift_files())
        self.assertEqual(
            hits,
            [],
            f"app source must use the MagratheanTelemetry package, not the crash library:\n{_format_hits(hits)}",
        )

    def test_mac_app_may_send_its_reports_and_nothing_wider(self):
        # Justification: the Mac app runs in the sandbox. Without the network
        # client permission its usage counts and crash reports never leave it,
        # and nothing says so. Any other permission needs a decision first.
        text = XCODE_PROJECT_FILE.read_text(encoding="utf-8")
        self.assertEqual(text.count("CODE_SIGN_ENTITLEMENTS = Tescam/Tescam.entitlements;"), 2)
        with MAC_ENTITLEMENTS.open("rb") as fh:
            entitlements = plistlib.load(fh)
        self.assertEqual(entitlements, {
            "com.apple.security.app-sandbox": True,
            "com.apple.security.files.user-selected.read-write": True,
            "com.apple.security.network.client": True,
        })

    def test_ios_target_registers_folder_documents(self):
        # Justification: Files handoff and SwiftUI import both need the
        # iOS app registered for folder documents, otherwise a Tescam
        # folder in Downloads can open to a no-op app launch.
        text = XCODE_PROJECT_FILE.read_text(encoding="utf-8")
        self.assertIn("INFOPLIST_FILE = Tescam/Tescam_iPad_Info.plist;", text)
        with IPAD_INFO_PLIST.open("rb") as fh:
            plist = plistlib.load(fh)
        document_types = plist.get("CFBundleDocumentTypes", [])
        flattened_types = {
            content_type
            for document_type in document_types
            for content_type in document_type.get("LSItemContentTypes", [])
        }
        self.assertIn("public.folder", flattened_types)
        self.assertIn("public.directory", flattened_types)
        self.assertTrue(plist.get("UISupportsDocumentBrowser"))
        self.assertTrue(plist.get("LSSupportsOpeningDocumentsInPlace"))


if __name__ == "__main__":
    unittest.main()
