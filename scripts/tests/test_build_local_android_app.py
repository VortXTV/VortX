"""Offline fixtures for the private debug build. No Gradle, SDK or kit required."""
import contextlib
import hashlib
import importlib.util
import io
import os
from pathlib import Path
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

SCRIPT = Path(__file__).resolve().parents[1] / "build-local-android-app.py"
spec = importlib.util.spec_from_file_location("build_local_android", SCRIPT)
app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(app)


class LocalBuild(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dir = Path(folder.name).resolve()
        self.repo = self.dir / "repo"
        self.work = self.dir / "work.noindex"
        for path in (self.repo, self.repo / "android", self.work):
            path.mkdir(mode=0o700)
        for field, value in (("ROOT", self.repo), ("ANDROID", self.repo / "android")):
            override = patch.object(app, field, value)
            override.start()
            self.addCleanup(override.stop)
        for name in app.PROVIDER_ASSETS:
            asset = self.repo / "app/Resources" / name
            asset.parent.mkdir(parents=True, exist_ok=True)
            asset.write_bytes(name.encode())
        self.pins = {abi: hashlib.sha256(abi.encode()).hexdigest() for abi in app.ABIS}

    def test_workspace_must_be_external_empty_owner_only_and_physical(self):
        self.assertEqual(app.new_workspace(self.work), self.work)
        link = self.dir / "alias"
        link.symlink_to(self.work, target_is_directory=True)
        for path in (link, self.repo / "android", self.work / ".." / self.work.name):
            with self.assertRaises(ValueError):
                app.new_workspace(path)
        self.work.chmod(0o755)
        with self.assertRaises(ValueError):
            app.new_workspace(self.work)
        self.work.chmod(0o700)
        (self.work / "old.apk").touch()
        with self.assertRaises(ValueError):
            app.new_workspace(self.work)

    def test_cli_refuses_other_tasks_repeated_inputs_and_abbreviations(self):
        valid = [item for key in ("kit", "record", "record-sha256", "revision", "scratch-root", "ndk",
                                  "java-home", "gradle-archive", "dependency-cache", "quickjs-archive")
                 for item in ("--" + key, "first")]
        with contextlib.redirect_stdout(io.StringIO()), patch.object(app, "check") as run:
            self.assertEqual(app.main(valid), 0)
            self.assertEqual(run.call_args.args[0].gradle_archive, "first")
        for bad in (valid + ["--kit", "second"], ["--ki"] + valid[1:], valid + ["assembleRelease"],
                    ["--gradle-home" if item == "--gradle-archive" else item for item in valid]):
            error = io.StringIO()
            with contextlib.redirect_stderr(error), self.assertRaises(SystemExit), patch.object(app, "check") as run:
                app.main(bad)
            run.assert_not_called()
            self.assertNotIn("first", error.getvalue())

    def test_only_two_offline_debug_tasks_and_no_inherited_properties(self):
        poison = {"GRADLE_OPTS": "-Pextra", "VORTX_ENGINE_CORE_DIR": "/elsewhere",
                  "TRAKT_CLIENT_SECRET": "fixture", "JAVA_TOOL_OPTIONS": "-Pextra", "VORTX_KEY_ALIAS": "fixture"}
        with patch.dict(os.environ, poison):
            env = app.environment(self.work, self.dir, self.dir, self.dir)
        self.assertTrue(all(env.get(k) != v for k, v in poison.items()))
        self.assertEqual(env["GRADLE_USER_HOME"], str(self.work / "gradle"))
        args = app.gradle_command(self.work)
        self.assertEqual(args[0], str(self.work / app.GRADLE / "bin/gradle"))
        self.assertEqual(args[-2:], [":app:assembleFullDebug", ":app:assemblePlayDebug"])
        for flag in ("--offline", "--no-build-cache", "--no-configuration-cache", "--no-daemon"):
            self.assertIn(flag, args)
        self.assertNotIn("-x", args)
        self.assertIn("-Pvortx.engine.coreDir=" + str(self.work / "no-source"), args)
        for token in ("debug.signingConfig = null", "jniLibs.setSrcDirs", "FETCHCONTENT_FULLY_DISCONNECTED=ON",
                      "Source build prohibited", "mergeFullDebugJniLibFolders", "mergePlayDebugJniLibFolders"):
            self.assertIn(token, app.INIT)
        self.assertIn("deny network-outbound", app.PROFILE)

    def test_forbid_signing_environment_and_local_properties_before_configuration(self):
        with patch.object(app.sys, "platform", "darwin"), patch.object(app, "SANDBOX", str(SCRIPT)):
            with patch.dict(os.environ, {"VORTX_KEYSTORE_PATH": "unused"}, clear=True), self.assertRaises(ValueError):
                app.preflight(None)
            (self.repo / "android/local.properties").symlink_to(self.dir / "absent")
            with patch.dict(os.environ, {}, clear=True), self.assertRaises(ValueError):
                app.preflight(None)

    @unittest.skipUnless(sys.platform == "darwin" and Path(app.SANDBOX).is_file(), "macOS sandbox required")
    def test_sandbox_blocks_normal_jni_and_checkout_writes(self):
        jni = self.repo / "android/app/src/main/jniLibs"
        jni.mkdir(parents=True)
        (jni / "old").write_bytes(b"stale")
        dist = self.work / app.GRADLE
        dist.mkdir()
        cmd = app.sandbox(self.work, self.work, dist, self.work, self.work)
        result = subprocess.run([*cmd, "/bin/sh", "-c",
                                 'set -e\n: > "$1/ok"\nif cat "$2" >/dev/null 2>&1; then exit 1; fi\n'
                                 'if ( : > "$3" ) 2>/dev/null; then exit 2; fi\n'
                                 'if ( : > "$4" ) 2>/dev/null; then exit 3; fi\nexit 0',
                                 "fixture", self.work, jni / "old", self.repo / "android/bad", dist / "bad"],
                                env={"PATH": "/usr/bin:/bin"}, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.work / "ok").is_file())
        self.assertFalse((self.repo / "android/bad").exists())
        self.assertFalse((dist / "bad").exists())

    def android_fixture(self):
        for group in (app.BUILD_FILES, app.SOURCE_DIRS):
            for name in group:
                path = app.ANDROID / name
                if group is app.BUILD_FILES:
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text("fixture\n")
                else:
                    path.mkdir(parents=True, exist_ok=True)
        (self.repo / "CHANGELOG.md").write_text("notes")
        component = b"public component"
        pin = hashlib.sha256(component).hexdigest()
        (app.ANDROID / "mpv-component.properties").write_text("sha256=" + pin + "\n")
        aar = app.ANDROID / ".gradle/vortx-mpv-components" / pin / "libmpv.aar"
        aar.parent.mkdir(parents=True)
        aar.write_bytes(component)
        return aar

    def test_writable_descriptors_keep_source_and_old_outputs_separate(self):
        aar = self.android_fixture()
        (self.repo / "app/Resources/jsproviders/runtime-preamble.js").write_bytes(b"Apple only")
        (app.ANDROID / "app/src/main/jniLibs").mkdir()
        (app.ANDROID / "app/build").mkdir()
        project = app.prepare_project(self.work)
        self.assertEqual(project, self.work / "project")
        for folder in (project, project / "app", project / "mpv-seam"):
            self.assertTrue(folder.is_dir() and not folder.is_symlink())
        for name in (*app.BUILD_FILES, *app.SOURCE_DIRS):
            self.assertEqual((project / name).resolve(strict=True), app.ANDROID / name)
        for name in ("app/src/main/jniLibs", "app/build", "local.properties", "mpv-seam/build"):
            self.assertFalse(os.path.lexists(project / name))
        staged = project / aar.relative_to(app.ANDROID)
        self.assertFalse(staged.is_symlink())
        self.assertEqual(staged.read_bytes(), aar.read_bytes())
        self.assertEqual((project.parent / "CHANGELOG.md").resolve(), self.repo / "CHANGELOG.md")
        self.assertIn(str(project), app.gradle_command(self.work))
        resources = self.work / "app/Resources"
        self.assertEqual({str(p.relative_to(resources)) for p in resources.rglob("*") if p.is_file()},
                         set(app.PROVIDER_ASSETS))
        for name in app.PROVIDER_ASSETS:
            staged = resources / name
            self.assertFalse(staged.is_symlink())
            self.assertEqual(staged.read_bytes(), name.encode())
            self.assertEqual(stat.S_IMODE(staged.stat().st_mode), 0o400)

    def test_provider_bundle_cannot_link_to_a_different_file(self):
        self.android_fixture()
        target = self.repo / "app/Resources/jsproviders/cheerio.bundle.js"
        target.unlink()
        target.symlink_to(self.repo / "CHANGELOG.md")
        with self.assertRaises(ValueError):
            app.prepare_project(self.work)

    def test_project_rejects_transitive_source_link(self):
        self.android_fixture()
        (app.ANDROID / "app/src/main/kotlin/extra").symlink_to(self.repo)
        with self.assertRaises(ValueError):
            app.prepare_project(self.work)

    def test_project_rejects_wrong_public_component_bytes(self):
        self.android_fixture().write_bytes(b"wrong")
        with self.assertRaises(ValueError):
            app.prepare_project(self.work)

    def gradle_fixture(self, extra=None):
        source = self.dir / "gradle-bin.zip"
        with zipfile.ZipFile(source, "w") as archive:
            archive.writestr(app.GRADLE + "/", b"")
            for name in ("lib/gradle-launcher-9.9.4.jar", "init.d/readme.txt", "bin/gradle"):
                archive.writestr(app.GRADLE + "/" + name, b"synthetic")
            if extra is not None:
                archive.writestr(extra, b"other")
        wrapper = app.ANDROID / "gradle/wrapper/gradle-wrapper.properties"
        wrapper.parent.mkdir(parents=True, exist_ok=True)
        wrapper.write_text("distributionUrl=https\\://services.gradle.org/distributions/gradle-9.9.4-bin.zip\n"
                           "distributionSha256Sum=" + app.digest(source) + "\n")
        return source, wrapper

    def test_gradle_uses_verified_snapshot_and_only_executable_launcher(self):
        source, _ = self.gradle_fixture()
        with patch.object(app, "GRADLE_SHA256", app.digest(source)):
            original = app.verified_archive
            def replace_after_digest(*args):
                data = original(*args)
                source.write_bytes(b"replaced")
                return data
            with patch.object(app, "verified_archive", replace_after_digest):
                dist = app.prepare_gradle(source, self.work)
        self.assertEqual(dist, self.work / app.GRADLE)
        self.assertEqual((dist / "bin/gradle").read_bytes(), b"synthetic")
        self.assertEqual(stat.S_IMODE((dist / "bin/gradle").stat().st_mode), 0o500)
        self.assertEqual(stat.S_IMODE((dist / "lib/gradle-launcher-9.9.4.jar").stat().st_mode), 0o400)

    def test_gradle_requires_official_pin_and_exact_single_wrapper_entries(self):
        source, wrapper = self.gradle_fixture()
        with self.assertRaises(ValueError):
            app.prepare_gradle(source, self.work)
        baseline = wrapper.read_text()
        with patch.object(app, "GRADLE_SHA256", app.digest(source)):
            for invalid in (baseline.splitlines()[0], baseline.replace("9.9.4", "9.9.3"),
                            baseline + baseline, baseline.replace(app.GRADLE_SHA256, "0" * 64)):
                wrapper.write_text(invalid)
                with self.assertRaises(ValueError):
                    app.prepare_gradle(source, self.work)
            wrapper.write_text(baseline)
            source.write_bytes(source.read_bytes() + b"changed")
            with self.assertRaises(ValueError):
                app.prepare_gradle(source, self.work)
        self.assertFalse((self.work / app.GRADLE).exists())

    def test_gradle_rejects_traversal_links_case_aliases_and_extra_init_scripts(self):
        symlink = zipfile.ZipInfo(app.GRADLE + "/lib/link")
        symlink.external_attr = (stat.S_IFLNK | 0o777) << 16
        for i, extra in enumerate((app.GRADLE + "/../escaped", "/outside", "wrong-dir/bin/gradle", symlink,
                                   app.GRADLE + "/BIN/GRADLE", app.GRADLE + "/init.d/injected.gradle.kts")):
            work = self.work / str(i)
            work.mkdir()
            source, _ = self.gradle_fixture(extra)
            with self.subTest(extra=extra), patch.object(app, "GRADLE_SHA256", app.digest(source)):
                with self.assertRaises(ValueError):
                    app.prepare_gradle(source, work)
                self.assertFalse((work / "escaped").exists())

    def test_quickjs_is_pinned_and_extracted_afresh(self):
        source = self.dir / "upstream.tar.xz"
        with tarfile.open(source, "w:xz") as archive:
            for name in ("quickjs.c", "LICENSE", "unneeded"):
                info = tarfile.TarInfo("quickjs-2026-06-04/" + name)
                info.size = 1
                archive.addfile(info, io.BytesIO(b"x"))
        with self.assertRaises(ValueError):
            app.prepare_quickjs(source, self.work / "qjs")
        with patch.object(app, "QUICKJS", app.digest(source)):
            original = app.verified_archive
            def replace_after_digest(*args):
                data = original(*args)
                source.write_bytes(b"changed")
                return data
            with patch.object(app, "verified_archive", replace_after_digest):
                app.prepare_quickjs(source, self.work / "qjs")
        self.assertEqual({p.name for p in (self.work / "qjs").iterdir()}, {"quickjs.c", "LICENSE"})

    def test_generated_fields_must_be_present_once_and_blank(self):
        path = self.work / "BuildConfig.java"
        text = "\n".join('public static final String ' + name + ' = "";' for name in sorted(app.FIELDS))
        path.write_text(text)
        app.check_config(path)
        for invalid in (text.replace('""', '"fixture"', 1), "", text + "\n" + text):
            path.write_text(invalid)
            with self.assertRaises(ValueError):
                app.check_config(path)

    def make_apk(self, flavor, change=None):
        app_dir = self.work / "out/app"
        config = app_dir / "generated/source/buildConfig" / flavor / "debug/com/vortx/android/BuildConfig.java"
        config.parent.mkdir(parents=True, exist_ok=True)
        config.write_text("\n".join('String ' + key + ' = "";' for key in app.FIELDS))
        path = app_dir / "outputs/apk" / flavor / "debug/local.apk"
        path.parent.mkdir(parents=True, exist_ok=True)
        files = {n: b"fixture" for n in ("AndroidManifest.xml", "resources.arsc", "classes.dex")}
        files.update({"assets/" + name: name.encode() for name in app.PROVIDER_ASSETS})
        for abi in app.ABIS:
            folder = "lib/" + abi + "/"
            files[folder + app.ENGINE] = abi.encode()
            files[folder + "libvortx_community_js.so"] = b"runtime"
            files[folder + "libvortx_storage.so"] = b"storage"
            if flavor == "full":
                for native in ("libmpv.so", "libavcodec.so", "libvortx_mpv_seam.so"):
                    files[folder + native] = b"full"
        if change:
            change(files)
        with zipfile.ZipFile(path, "w") as out:
            for name, data in files.items():
                out.writestr(name, data)
        return path

    def test_reject_missing_changed_or_extra_provider_assets_in_apk(self):
        for change in (
            lambda files: files.pop("assets/jsproviders/crypto-js.min.js"),
            lambda files: files.pop("assets/licenses/jsproviders/cheerio-dependencies.txt"),
            lambda files: files.update({"assets/jsproviders/cheerio.bundle.js": b"stub"}),
            lambda files: files.update({"assets/jsproviders/runtime-preamble.js": b"unexpected"}),
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                app.check_apk(self.make_apk("play", change), "play", self.pins)

    def test_verify_both_flavors_and_development_id(self):
        for flavor in ("full", "play"):
            self.make_apk(flavor)
        def inspect(*args):
            return ("package: name='" + app.APP_ID + "'\napplication-debuggable\n").encode()
        result = app.verify_products(self.work, self.pins, inspect, self.dir)
        self.assertEqual(set(result), {"full", "play"})
        with self.assertRaises(ValueError):
            app.verify_products(self.work, self.pins, lambda *_: b"package: name='com.vortx.android'\n", self.dir)
        (self.work / "out/app/outputs/other.apk").touch()
        with self.assertRaises(ValueError):
            app.verify_products(self.work, self.pins, inspect, self.dir)

    def test_reject_wrong_kit_engine_abis_signing_and_cross_flavor_libraries(self):
        for entry in ("lib/x86_64/libvortx_ffi.so", "lib/x86/libvortx_ffi.so", "META-INF/CERT.RSA",
                      "lib/arm64-v8a/libvortx_engine.so", "lib/arm64-v8a/libmpv.so", "lib/x86_64/libavcodec.so"):
            with self.subTest(entry=entry), self.assertRaises(ValueError):
                path = self.make_apk("play", lambda files: files.update({entry: b"unexpected"}))
                app.check_apk(path, "play", self.pins)
        for entry in ("lib/x86_64/libvortx_ffi.so", "lib/arm64-v8a/libvortx_mpv_seam.so",
                      "lib/armeabi-v7a/libvortx_storage.so", "classes.dex"):
            with self.subTest(entry=entry), self.assertRaises((ValueError, KeyError)):
                path = self.make_apk("full", lambda files: files.pop(entry))
                app.check_apk(path, "full", self.pins)

    def test_reject_apk_signing_block(self):
        path = self.make_apk("play")
        with zipfile.ZipFile(path) as apk:
            end = apk.start_dir
        with path.open("r+b") as stream:
            stream.seek(end - 16)
            stream.write(b"APK Sig Block 42")
        with self.assertRaises(ValueError):
            app.check_apk(path, "play", self.pins)


if __name__ == "__main__":
    unittest.main()
