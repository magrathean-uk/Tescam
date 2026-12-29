"""What ``script/test_native.sh`` asks Xcode for.

The mobile UI tests belong to another scheme and other devices than the Mac
tests. A stand-in ``xcodebuild`` writes down its arguments, so this runs
without Xcode; it does not show that the tests themselves pass.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent


@unittest.skipIf(os.name == "nt", "the script and the stand-in tool are shell scripts")
class NativeTestScriptTests(unittest.TestCase):
    def run_script(self, *arguments: str, **variables: str) -> tuple[int, list[str]]:
        with tempfile.TemporaryDirectory() as folder:
            tool = Path(folder) / "xcodebuild"
            tool.write_text('#!/bin/sh\nprintf \'%s\\n\' "$@" > "$RECORDED_ARGUMENTS"\n', encoding="utf-8")
            tool.chmod(0o755)
            build_environment = Path(folder) / "build-env.sh"
            build_environment.write_text("", encoding="utf-8")
            recorded = Path(folder) / "arguments"
            environment = {name: value for name, value in os.environ.items() if not name.startswith("TESCAM_")}
            environment.update(
                PATH=f"{folder}{os.pathsep}{os.environ['PATH']}",
                RECORDED_ARGUMENTS=str(recorded),
                TESCAM_BUILD_ENV=str(build_environment),
                **variables,
            )
            result = subprocess.run(
                ["bash", str(REPO_ROOT / "script" / "test_native.sh"), *arguments],
                env=environment, capture_output=True, text=True, timeout=60,
            )
            lines = recorded.read_text(encoding="utf-8").splitlines() if recorded.exists() else []
            return result.returncode, lines

    @staticmethod
    def values(arguments: list[str], option: str) -> list[str]:
        return [value for name, value in zip(arguments, arguments[1:]) if name == option]

    def test_mac_tests_run_on_the_mac(self):
        for selector in ([], ["TescamUITests"], ["TescamTests/TrimAlignmentTests"]):
            with self.subTest(selector=selector):
                code, arguments = self.run_script(*selector)
                self.assertEqual(code, 0)
                self.assertEqual(self.values(arguments, "-scheme"), ["Tescam"])
                self.assertEqual(self.values(arguments, "-destination"), ["platform=macOS"])
                self.assertIn(f"-only-testing:{(selector or ['TescamTests'])[0]}", arguments)

    def test_mobile_tests_run_on_a_phone_and_a_tablet(self):
        for selector in ("TescamMobileUITests", "TescamMobileUITests/ExportControlsUITests"):
            with self.subTest(selector=selector):
                code, arguments = self.run_script(selector)
                self.assertEqual(code, 0)
                self.assertEqual(self.values(arguments, "-scheme"), ["Tescam iPad"])
                phone, tablet = self.values(arguments, "-destination")
                self.assertTrue(phone.startswith("platform=iOS Simulator,name=iPhone"), phone)
                self.assertTrue(tablet.startswith("platform=iOS Simulator,name=iPad"), tablet)
                self.assertIn(f"-only-testing:{selector}", arguments)

    def test_other_simulators_can_be_named(self):
        _, arguments = self.run_script(
            "TescamMobileUITests", TESCAM_PHONE_SIM="Small Phone", TESCAM_PAD_SIM="Large Tablet"
        )
        self.assertEqual(
            self.values(arguments, "-destination"),
            ["platform=iOS Simulator,name=Small Phone", "platform=iOS Simulator,name=Large Tablet"],
        )

    def test_an_unknown_target_is_refused(self):
        self.assertEqual(self.run_script("SomeOtherTests"), (2, []))


if __name__ == "__main__":
    unittest.main()
