"""The shared release Xcode selection: one exact Xcode, build and SDK set, or no selection at all.

Runs a copy of scripts/select-release-xcode.sh whose app path points at a synthetic bundle, with xcrun and sudo
replaced by local stand-ins. No real Xcode, sudo or GitHub context is touched.
"""
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/select-release-xcode.sh"
APP_LINE = "readonly XCODE_APP=/Applications/Xcode_27.2.app\n"
GOOD_INFO = "Xcode 27.2\nBuild version 27B52\n"
SDKS = ("appletvos", "appletvsimulator", "iphoneos", "iphonesimulator", "macosx")


def executable(path, body):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/bash\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class SelectReleaseXcode(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.applications = self.root / "Applications"
        self.applications.mkdir()
        self.tools = self.root / "tools"
        self.log = self.root / "sudo.log"
        # xcrun answers from a per-SDK file so each case can change one SDK; a missing file means no SDK.
        executable(self.tools / "xcrun",
                   '[ "$1" = --sdk ] && [ "$3" = --show-sdk-version ] || exit 97\n'
                   '[ -n "$DEVELOPER_DIR" ] || exit 98\n'
                   'cat "$DEVELOPER_DIR/test-sdk-$2" 2>/dev/null || { echo "xcrun: no $2 SDK" >&2; exit 1; }\n')
        executable(self.tools / "sudo", f'printf "%s\\n" "$*" >> "{self.log}"\n')

    def install(self, name="Xcode_27.2.app", info=GOOD_INFO, sdks=None, works=True):
        app = self.applications / name
        developer = app / "Contents/Developer"
        executable(developer / "usr/bin/xcodebuild",
                   ('[ "$1" = -version ] || exit 97\n' f'printf %s "{info}"\n') if works else "exit 1\n")
        for sdk in SDKS:
            version = (sdks or {}).get(sdk, "27.2")
            if version is not None:
                (developer / f"test-sdk-{sdk}").write_text(version + "\n")
        return app

    def run_selection(self, environment_file=True):
        source = SCRIPT.read_text()
        self.assertEqual(source.count(APP_LINE), 1)
        copy = self.root / "select-release-xcode.sh"
        copy.write_text(source.replace(APP_LINE, f"readonly XCODE_APP={self.applications}/Xcode_27.2.app\n"))
        self.github_env = self.root / "github-env"
        environment = {"PATH": f"{self.tools}:/usr/bin:/bin", "HOME": str(self.root)}
        if environment_file:
            environment["GITHUB_ENV"] = str(self.github_env)
        return subprocess.run(["bash", str(copy)], env=environment, capture_output=True, text=True, timeout=60)

    def assert_refused(self, result, reason):
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("::error::", result.stdout)
        self.assertRegex(result.stdout, reason)
        # A refused selection changes nothing: no xcode-select switch and nothing exported to later steps.
        self.assertFalse(self.log.exists())
        self.assertFalse(self.github_env.exists() and self.github_env.read_text())

    def test_the_reviewed_xcode_is_selected_and_exported_by_its_real_path(self):
        app = self.install()
        result = self.run_selection()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.github_env.read_text(),
                         f"DEVELOPER_DIR={app}/Contents/Developer\nSELECTED_XCODE={app}\n")
        self.assertEqual(self.log.read_text(), f"xcode-select -s {app}\n")
        self.assertIn("Selected Xcode 27.2 (27B52)", result.stdout)

    def test_a_symlinked_app_path_resolves_to_the_real_bundle(self):
        real = self.install(name="Xcode_27.2.0.app")
        (self.applications / "Xcode_27.2.app").symlink_to(real)
        result = self.run_selection()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.github_env.read_text(),
                         f"DEVELOPER_DIR={real}/Contents/Developer\nSELECTED_XCODE={real}\n")

    def test_a_missing_app_is_never_replaced_by_another_xcode(self):
        # Neither the image default nor a newer or preview Xcode stands in for the reviewed one.
        for name in ("Xcode.app", "Xcode_27.1.app", "Xcode_27.3.app", "Xcode_27_beta_3.app", "Xcode_28_beta.app"):
            self.install(name=name)
        self.assert_refused(self.run_selection(), "is not installed at")

    def test_any_other_version_or_build_is_refused(self):
        for info in ("Xcode 27.1\nBuild version 27A9275\n", "Xcode 27.2\nBuild version 27B5\n",
                     "Xcode 27.2\nBuild version 27B52a\n", "Xcode 27.2.1\nBuild version 27B52\n",
                     "Xcode 27.3\nBuild version 27C5\n", "Xcode 27.2 beta\nBuild version 27B52\n",
                     "Xcode 27.2\nBuild version 27B52\nextra\n", "Build version 27B52\nXcode 27.2\n", ""):
            with self.subTest(info=info):
                for child in self.applications.iterdir():
                    subprocess.run(["rm", "-rf", str(child)], check=True)
                self.install(info=info)
                self.assert_refused(self.run_selection(), "not Xcode 27.2 build 27B52")

    def test_an_xcodebuild_that_does_not_run_is_refused(self):
        self.install(works=False)
        self.assert_refused(self.run_selection(), "does not run")

    def test_every_platform_sdk_must_be_exactly_27_2(self):
        for sdk in SDKS:
            for version, reason in (("27.0", f"the {sdk} SDK is 27.0, not 27.2"),
                                    ("27.1", f"the {sdk} SDK is 27.1, not 27.2"),
                                    ("27.2.1", f"the {sdk} SDK is 27.2.1, not 27.2"),
                                    (None, f"the {sdk} SDK is missing")):
                with self.subTest(sdk=sdk, version=version):
                    for child in self.applications.iterdir():
                        subprocess.run(["rm", "-rf", str(child)], check=True)
                    self.install(sdks={sdk: version})
                    self.assert_refused(self.run_selection(), re.escape(reason))

    def test_no_github_env_means_no_selection(self):
        self.install()
        result = self.run_selection(environment_file=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("GITHUB_ENV is not set", result.stdout)
        self.assertFalse(self.log.exists())

    def test_the_pin_is_exact_and_has_no_fallback(self):
        source = SCRIPT.read_text()
        for constant in ("readonly XCODE_APP=/Applications/Xcode_27.2.app\n", "readonly XCODE_VERSION=27.2\n",
                         "readonly XCODE_BUILD=27B52\n", "readonly SDK_VERSION=27.2\n",
                         "readonly SDKS=(appletvos appletvsimulator iphoneos iphonesimulator macosx)\n"):
            with self.subTest(constant=constant):
                self.assertEqual(source.count(constant), 1)
        code = "\n".join(line for line in source.splitlines() if not line.lstrip().startswith("#"))
        for forbidden in ("sort -V", "xcode-select -p", "Xcode_*", "ls -d", "version_at_least", "/Applications/Xcode.app"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, code)
        self.assertTrue(os.access(SCRIPT, os.X_OK))


if __name__ == "__main__":
    unittest.main()
