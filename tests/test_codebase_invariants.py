"""Tripwire tests for codebase-wide invariants.

These tests read the shipping Python and Swift source, the iPhone and
iPad property list and the Xcode project as text. They hold only rules
that are about the text itself: calls that must stay out and settings
that must stay in. How the app behaves or looks is tested by running
it, in ``TescamTests/`` and ``TescamUITests/``. They are cheap (pure
file walks; no subprocess), so a call to a shell or to eval surfaces
immediately.

Each forbidden pattern carries a justification comment so a future
maintainer can decide whether to delete the rule or update the test
when behaviour legitimately needs to change.
"""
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
    for path in paths:
        try:
            text = path.read_text(encoding="utf-8")
        except OSError:
            continue
        for index, line in enumerate(text.splitlines(), start=1):
            if pattern.search(line):
                hits.append((path, index, line.rstrip()))
    return hits


def _format_hits(hits: list[tuple[Path, int, str]]) -> str:
    return "\n".join(f"  {path.relative_to(REPO_ROOT)}:{line}: {body}" for path, line, body in hits)


class ForbiddenPatternTests(unittest.TestCase):
    """Patterns that must never appear in the shipping CLI source.

    Each test pins one rule. If a pattern legitimately has to come
    back (e.g. a documented exception), update the matching rule
    here in the same commit.
    """

    def test_shell_true_is_never_used_in_subprocess_calls(self):
        # Justification: every subprocess invocation in
        # tescam_cli/process_tools.py builds an argv list and passes
        # it to subprocess.Popen WITHOUT shell=True. Reintroducing
        # shell=True would let user-controlled paths reach shell
        # metacharacters.
        pattern = re.compile(r"\bshell\s*=\s*True\b")
        hits = _grep_lines(pattern, _shipping_python_files())
        self.assertEqual(hits, [], f"shell=True must not appear in shipping CLI source:\n{_format_hits(hits)}")

    def test_os_system_is_never_used(self):
        # Justification: same reasoning as shell=True; os.system
        # invokes /bin/sh -c with the input string and inherits
        # injection risk.
        pattern = re.compile(r"\bos\.system\(")
        hits = _grep_lines(pattern, _shipping_python_files())
        self.assertEqual(hits, [], f"os.system() must not appear in shipping CLI source:\n{_format_hits(hits)}")

    def test_dynamic_eval_and_exec_are_never_used(self):
        # Justification: the CLI never needs to evaluate user-supplied
        # code; eval / exec on any string risks remote code execution
        # if the input ever flows from a Tescam-derived path or env
        # var. Limit to the literal call form `eval(` / `exec(` so
        # words like "evaluate" and "execute" in comments are fine.
        eval_pattern = re.compile(r"(?<![A-Za-z_])eval\(")
        exec_pattern = re.compile(r"(?<![A-Za-z_])exec\(")
        hits = _grep_lines(eval_pattern, _shipping_python_files()) + _grep_lines(
            exec_pattern, _shipping_python_files()
        )
        self.assertEqual(hits, [], f"eval()/exec() must not appear in shipping CLI source:\n{_format_hits(hits)}")

    def test_dynamic_import_is_never_used(self):
        # Justification: regular `import` statements flow through the
        # well-known module resolution path; __import__ on a runtime
        # string is suspicious in CLI code that does not need plugin
        # loading. If we ever add a real plugin system, document it
        # and update this rule.
        pattern = re.compile(r"(?<![A-Za-z_])__import__\(")
        hits = _grep_lines(pattern, _shipping_python_files())
        self.assertEqual(hits, [], f"__import__() must not appear in shipping CLI source:\n{_format_hits(hits)}")

    def test_break_system_packages_is_never_committed(self):
        # Justification: --break-system-packages bypasses PEP 668
        # protection and is a developer convenience for Linux-managed
        # Python installs. It must never be committed to shipping
        # source — it would leak into pip install commands the CLI
        # might construct (none today, but the rule is cheap to keep).
        pattern = re.compile(r"--break-system-packages")
        hits = _grep_lines(pattern, _shipping_python_files())
        self.assertEqual(
            hits,
            [],
            f"--break-system-packages must not appear in shipping CLI source:\n{_format_hits(hits)}",
        )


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

    def test_both_apps_count_coming_to_the_foreground(self):
        # Justification: starting the telemetry does not count the app as
        # opened, because the system also launches apps in the background. Only
        # sceneBecameActive() does, so an entry point that never calls it would
        # drop out of the usage counts without an error. Development builds
        # leave the telemetry out, so the native tests cannot see it.
        for name, foreground in (
            ("Main.swift", r"func applicationDidBecomeActive\(_ notification: Notification\) \{\s*"),
            ("IPadMain.swift", r"\.onChange\(of: scenePhase\) \{ _, phase in\s*if phase == \.active \{\s*"),
        ):
            source = (SWIFT_SHIPPING_ROOT / name).read_text(encoding="utf-8")
            self.assertIn("TescamTelemetry.start()", source)
            self.assertRegex(source, foreground + r"TescamTelemetry\.sceneBecameActive\(\)")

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

    def test_ios_target_supports_portrait_and_landscape(self):
        # Justification: the iOS app is a proper portrait-first phone/pad app with
        # a dedicated vertical workspace (IOSPhoneWorkspace) plus a landscape review
        # workspace, so portrait and both landscape orientations are all unlocked.
        # The target names its own property list, so only that file has an effect.
        text = XCODE_PROJECT_FILE.read_text(encoding="utf-8")
        with IPAD_INFO_PLIST.open("rb") as fh:
            plist = plistlib.load(fh)
        phone = {
            "UIInterfaceOrientationPortrait",
            "UIInterfaceOrientationLandscapeLeft",
            "UIInterfaceOrientationLandscapeRight",
        }
        self.assertEqual(set(plist["UISupportedInterfaceOrientations"]), phone)
        # A window that can be resized on iPad needs all four.
        self.assertEqual(
            set(plist["UISupportedInterfaceOrientations~ipad"]),
            phone | {"UIInterfaceOrientationPortraitUpsideDown"},
        )
        self.assertIn('TARGETED_DEVICE_FAMILY = "1,2";', text)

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

    def test_native_writer_uses_supported_encoder_specification_key(self):
        # Justification: AVAssetWriter rejects the raw
        # "AVVideoEncoderSpecification" key at runtime; use the SDK key where
        # the SDK exposes it and never ship the crashing raw key.
        source = (SWIFT_SHIPPING_ROOT / "NativeExportController.swift").read_text(encoding="utf-8")
        self.assertIn("private static func hardwareEncoderSpecification()", source)
        self.assertIn("settings[AVVideoEncoderSpecificationKey]", source)
        self.assertNotIn('"AVVideoEncoderSpecification"', source)
        self.assertIn("#if !targetEnvironment(simulator)", source)

    def test_buttons_use_system_styles(self):
        # Justification: system button styles own their shape, sizing, press
        # and disabled states. Hand-drawn look-alikes drift from the platform
        # on every OS release.
        hits = _grep_lines(re.compile(r"struct \w+\s*:\s*(?:Primitive)?ButtonStyle\b"), _shipping_swift_files())
        self.assertEqual(hits, [], f"use a system button style:\n{_format_hits(hits)}")

    def test_ios_does_not_force_dark_appearance(self):
        # Justification: both platforms follow the system appearance, so nothing
        # in the shipping sources may pin a colour scheme.
        hits = _grep_lines(re.compile(r"\.preferredColorScheme\("), _shipping_swift_files())
        self.assertEqual(hits, [], f"the app must follow the system appearance:\n{_format_hits(hits)}")

    def test_ios_first_screen_leads_to_finished_videos(self):
        # Justification: a video of an earlier launch waits in temporary storage
        # and must be reachable while no footage is open. The iPhone and iPad
        # views have no test target of their own.
        source = (SWIFT_SHIPPING_ROOT / "ContentView.swift").read_text(encoding="utf-8")

        def view(name: str) -> str:
            found = re.search(rf"^private struct {name}: View \{{\n.*?^\}}$", source, re.MULTILINE | re.DOTALL)
            self.assertIsNotNone(found, f"{name} is missing")
            return found.group(0)

        self.assertIn("state.openableExports", view("OnboardingScreen"))
        self.assertIn("navigationDestination(isPresented: $showsFinishedVideos)", view("IOSContentView"))
        self.assertIn(
            "onChange(of: showsOnboarding) { if !showsOnboarding { showsFinishedVideos = false } }",
            view("IOSContentView"),
            "the page must not cover a scan or the workspace",
        )
        self.assertIn("FinishedVideoRow(state: state, job: $0)", view("FinishedVideosScreen"))


class TestSurfaceTests(unittest.TestCase):
    """Sanity checks on the test surface itself.

    These guard against the tripwire pattern silently passing because
    the file walk found nothing — e.g. if the path constants drift to
    point at an empty directory.
    """

    def test_shipping_root_exists_and_has_python_files(self):
        self.assertTrue(SHIPPING_ROOT.is_dir(), f"{SHIPPING_ROOT} must be a directory")
        files = list(_shipping_python_files())
        self.assertGreaterEqual(len(files), 5, "expected at least a handful of .py files under tescam_cli/")

    def test_swift_shipping_root_exists_and_has_swift_files(self):
        self.assertTrue(SWIFT_SHIPPING_ROOT.is_dir(), f"{SWIFT_SHIPPING_ROOT} must be a directory")
        files = list(_shipping_swift_files())
        self.assertGreaterEqual(len(files), 5, "expected at least a handful of .swift files under Tescam/")

    def test_grep_helper_actually_finds_real_lines(self):
        # If `_grep_lines` quietly returns [] for everything, the
        # forbidden-pattern tests would pass vacuously. Pin one
        # known-present token (the relative-import form used across
        # the shipping CLI) to prove the walker reads files for real.
        pattern = re.compile(r"^from \.")
        hits = _grep_lines(pattern, _shipping_python_files())
        self.assertGreater(
            len(hits),
            0,
            "_grep_lines must surface real matches; failing here means the walker is broken",
        )


if __name__ == "__main__":
    unittest.main()
