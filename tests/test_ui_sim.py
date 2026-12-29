"""script/ui_sim.sh, run against stand-ins for Xcode and the simulator."""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "script" / "ui_sim.sh"

# Builds the product of the configuration it is asked for, where it is asked to.
XCODEBUILD = """#!/usr/bin/env bash
while (( $# )); do
  case "$1" in
    -configuration) configuration="$2"; shift ;;
    -derivedDataPath) derived="$2"; shift ;;
  esac
  shift
done
echo built >> "$FAKE/builds"
[[ -n "${FAKE_NO_PRODUCT:-}" ]] || mkdir -p "$derived/Build/Products/$configuration-iphonesimulator/Tescam.app"
"""

XCRUN = """#!/usr/bin/env bash
case "$2" in
  install) printf '%s\\n' "$4" >> "$FAKE/installed" ;;
  get_app_container) printf '%s\\n' "$FAKE/container" ;;
  launch)
    if [[ -n "${SIMCTL_CHILD_TESCAM_DEBUG_SOURCE:-}" ]]; then
      printf 'mode=%s\\n' "$SIMCTL_CHILD_TESCAM_UI_TEST_MODE" >> "$FAKE/launches"
    fi ;;
  io) echo picture > "$5" ;;
esac
"""

# The order in which find lists a folder is not defined, so the tests choose it.
FIND = """#!/usr/bin/env bash
set -o pipefail
"$REAL_FIND" "$@" | LC_ALL=C sort $FAKE_FIND_ORDER
"""


@unittest.skipIf(os.name == "nt", "the script runs on macOS and needs bash")
class SimulatorScriptTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.derived = self.root / "derived"
        tools = self.root / "bin"
        tools.mkdir()
        for name, text in {
            "xcodebuild": XCODEBUILD,
            "xcrun": XCRUN,
            "find": FIND,
            "sleep": "#!/usr/bin/env bash\n",
        }.items():
            (tools / name).write_text(text)
            (tools / name).chmod(0o755)
        build_env = self.root / "build-env.sh"
        build_env.write_text(f'XCODE_DERIVED_DATA_PATH="{self.derived}"\n')
        self.env = {key: value for key, value in os.environ.items() if not key.startswith(("TESCAM_", "SIMCTL_"))}
        self.env.update(
            PATH=f"{tools}{os.pathsep}{os.environ['PATH']}",
            FAKE=str(self.root),
            FAKE_FIND_ORDER="",
            REAL_FIND=shutil.which("find"),
            TESCAM_BUILD_ENV=str(build_env),
        )

    def run_script(self, **env):
        return subprocess.run(
            ["bash", str(SCRIPT), str(self.root / "shot.png")],
            env={**self.env, **env}, capture_output=True, text=True, timeout=60,
        )

    def footage(self, *names):
        event = self.root / "footage" / "SentryClips" / "2026-01-02_03-04-05"
        event.mkdir(parents=True)
        for name in names:
            (event / name).write_bytes(b"synthetic")
        return str(self.root / "footage")

    def log(self, name):
        path = self.root / name
        return path.read_text().splitlines() if path.exists() else []

    def assert_launched(self, result, mode):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.log("launches"), [f"mode={mode}"])

    def assert_refused(self, result, message):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertEqual(self.log("launches"), [])

    def test_supplied_clips_open_whatever_the_case_of_their_extension(self):
        for extension in ("mp4", "MP4", "mov", "MoV"):
            with self.subTest(extension=extension):
                source = self.footage(f"2026-01-02_03-04-05-front.{extension}")
                self.assert_launched(self.run_script(TESCAM_FOOTAGE=source), mode="")
                shutil.rmtree(source)
                (self.root / "launches").unlink()

    def test_no_source_opens_demo(self):
        self.assert_launched(self.run_script(), mode="sample")

    def test_a_source_without_clips_is_refused(self):
        for names in (
            (),
            ("event.json", "._2026-01-02_03-04-05-front.mp4"),
            ("event.mp4",),
            ("holiday.MOV", "2026-01-02_03-04-05.mp4"),
        ):
            with self.subTest(names=names):
                source = self.footage(*names)
                self.assert_refused(self.run_script(TESCAM_FOOTAGE=source), "No recordings in")
                shutil.rmtree(source)

    def test_a_source_without_sentry_clips_is_refused_before_the_build(self):
        self.assert_refused(self.run_script(TESCAM_FOOTAGE=str(self.root / "missing")), "No SentryClips")
        self.assertEqual(self.log("builds"), [])

    def test_demo_on_request_needs_no_usable_source(self):
        for mode, source in (("sample", self.footage("event.json")), ("Sample", str(self.root / "missing"))):
            with self.subTest(mode=mode):
                self.assert_launched(self.run_script(TESCAM_FOOTAGE=source, TESCAM_UI_TEST_MODE=mode), mode=mode)
                (self.root / "launches").unlink()

    def test_the_debug_product_is_installed_beside_a_release_one(self):
        products = self.derived / "Build" / "Products"
        (products / "Release-iphonesimulator" / "Tescam.app").mkdir(parents=True)
        for order in ("", "-r"):
            with self.subTest(order=order):
                self.assertEqual(self.run_script(FAKE_FIND_ORDER=order).returncode, 0)
                self.assertEqual(self.log("installed"), [str(products / "Debug-iphonesimulator" / "Tescam.app")])
                (self.root / "installed").unlink()

    def test_a_release_product_alone_is_refused(self):
        (self.derived / "Build" / "Products" / "Release-iphonesimulator" / "Tescam.app").mkdir(parents=True)
        self.assert_refused(self.run_script(FAKE_NO_PRODUCT="1"), "The build left no app at")
        self.assertEqual(self.log("installed"), [])


if __name__ == "__main__":
    unittest.main()
