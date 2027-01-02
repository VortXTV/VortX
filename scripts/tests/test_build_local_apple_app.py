"""Offline contributor app checks. No Xcode build, package resolution or account access."""
import contextlib
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "build-local-apple-app.py"
spec = importlib.util.spec_from_file_location("local_apple_app", SCRIPT)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)


class LocalApps(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name).resolve()

    def test_debug_commands_never_inherit_environment(self):
        for name in tool.TARGETS:
            cmd = tool.build_command("example.xcodeproj", "cache", "private", name)
            self.assertEqual(cmd[cmd.index("-configuration") + 1], "Debug")
            self.assertEqual(cmd[-1], "build")
            self.assertIn("CODE_SIGNING_ALLOWED=NO", cmd)
            self.assertIn("-disableAutomaticPackageResolution", cmd)
            self.assertIn("-onlyUsePackageVersionsFromResolvedFile", cmd)
            self.assertIn("-skipPackageUpdates", cmd)
            self.assertNotIn("archive", cmd)
            self.assertNotIn("Release", cmd)
        with patch.dict(tool.os.environ, {"XCODE_XCCONFIG_FILE": "unexpected"}, clear=True):
            with patch.object(subprocess, "run") as run:
                tool.run(self.work, "example")
                args, kwargs = run.call_args
                self.assertEqual(args[0][0], "/usr/bin/sandbox-exec")
                self.assertIn("deny network-outbound", args[0][2])
                self.assertNotIn("XCODE_XCCONFIG_FILE", kwargs["env"])
                self.assertEqual(Path(kwargs["env"]["HOME"]), self.work / "home")
                for key in ("SWIFTPM_MODULECACHE_OVERRIDE", "CLANG_MODULE_CACHE_PATH"):
                    self.assertEqual(Path(kwargs["env"][key]), self.work / "modules")

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "macOS sandbox required")
    def test_verifier_temporary_files_stay_in_the_isolated_directory(self):
        folder = self.work / "work with spaces"
        folder.mkdir()
        (folder / "tmp").mkdir()
        (folder / "home").mkdir()
        args = tool.verification_command(folder)
        result = tool.run(folder, *args, "/bin/bash", "-c", "mktemp -d")
        self.assertEqual(Path(result.decode().strip()).parent, folder / "tmp")
        with self.assertRaises(subprocess.CalledProcessError):
            tool.run(folder, *args, "/bin/bash", "-c", "mktemp -u")
        with self.assertRaises(subprocess.CalledProcessError) as refused:
            tool.run(folder, *args, "swift", "package", "dump-package", "--package-path", self.work)
        self.assertEqual(refused.exception.returncode, 64)
        with self.assertRaises(ValueError):
            tool.verification_command(self.work / "bad:path")

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "macOS sandbox required")
    def test_only_project_generation_can_use_xcodegen_scratch(self):
        root = tool.darwin_temp()
        with tempfile.TemporaryDirectory(prefix="NSIRD_xcodegen_Test", dir=root / "TemporaryItems") as path:
            folder = Path(path)
            with self.assertRaises(subprocess.CalledProcessError):
                tool.run(self.work, "/usr/bin/touch", folder / "other")
            self.assertFalse((folder / "other").exists())
            rules = tool.sandbox(self.work, (), generator=True)
            subprocess.run(["/usr/bin/sandbox-exec", "-p", rules, "/usr/bin/touch", folder / "generated"],
                           check=True, env=tool.clean_env(self.work))
            self.assertTrue((folder / "generated").is_file())
            self.assertIn("deny network-outbound", rules)

    def test_kit_gate_requires_exact_success(self):
        args = tool.parse([part for key in ("kit", "record", "record-sha256", "revision",
                                              "packages", "lock", "mpvkit", "scratch-root")
                           for part in ("--" + key, "unused")])
        with patch.object(subprocess, "run") as run:
            run.return_value.stdout = b""
            with self.assertRaises(ValueError):
                tool.verify_kit(args, self.work)
            self.assertIn("--record-sha256", run.call_args.args[0])
            self.assertIn("--revision", run.call_args.args[0])
        args.scratch_root = self.work
        args.kit = self.work / "symlink"
        args.kit.symlink_to(self.work)
        with self.assertRaises(ValueError):
            tool.validate_paths(args)

    def test_unsupported_and_repeated_arguments(self):
        args = [part for key in ("kit", "record", "record-sha256", "revision", "packages", "lock",
                                  "mpvkit", "scratch-root") for part in ("--" + key, "unused")]
        with contextlib.redirect_stderr(io.StringIO()):
            for extra in (["--kit", "other"], ["--configuration", "Release"], ["--sign"], ["archive"]):
                with self.assertRaises(SystemExit):
                    tool.parse(args + extra)

    def test_lock_drift_refused(self):
        lock = self.work / "Package.resolved"
        lock.write_text(json.dumps({"pins": [{"identity": "unexpected"}]}))
        with self.assertRaises(ValueError):
            tool.public_pins(lock)

    def test_map_rejects_wrong_provider_or_dead_symbols(self):
        archive = self.work / "libvortx_ffi.a"
        archive.write_bytes(b"test")
        pin = hashlib.sha256(b"test").hexdigest()
        path = self.work / "test.map"
        prefix = "# Object files:\n[ 1] " + str(archive) + "(engine.o)\n# Sections:\n# Symbols:\n"
        live = "".join("0x0 0x1 [ 1] _vortx_" + name + "\n" for name in
                       ("init_runtime", "resource_host_load_json", "resolve_json", "dispatch_json", "server_start"))
        path.write_text(prefix + live)
        tool.verify_map(path, archive, pin, True)
        with self.assertRaises(ValueError):
            tool.verify_map(path, archive, "0" * 64, True)
        duplicate = prefix.replace("# Sections:", "[ 1] unrelated.o\n# Sections:")
        for bad in (duplicate + live, prefix + live + live, prefix + prefix + live, prefix + live.replace("[ 1]", "[ 2]"), prefix + "# Dead Stripped Symbols:\n" + live,
                    prefix.replace("libvortx_", "other_") + live, prefix + live.replace("server_start", "other")):
            path.write_text(bad)
            with self.assertRaises(ValueError):
                tool.verify_map(path, archive, pin, True)

    def test_pin_checks_all_build_inputs_and_omits_private_metadata(self):
        package = self.work / "fixture"
        package.mkdir()
        (package / ".git").mkdir()
        (package / ".git/config").write_text("unrelated")
        (package / "Package.swift").write_text("fixture")
        (package / "Sources").mkdir()
        (package / "Sources/main.swift").write_text("a")
        (package / "Sources/binary").write_bytes(b"b")
        files = ("Package.swift", "Sources")
        pin = tool.tree_pin(package, files)
        tool.stage_inputs(package, self.work / "ok", files, pin)
        self.assertFalse((self.work / "ok/.git").exists())
        for path in ("Package.swift", "Sources/untracked.swift", "Sources/binary"):
            target = package / path
            old = target.read_bytes() if target.exists() else None
            target.write_bytes(b"changed")
            with self.assertRaises(ValueError):
                tool.stage_inputs(package, self.work / "refused", files, pin)
            if old is None:
                target.unlink()
            else:
                target.write_bytes(old)
        (package / "Sources/escape").symlink_to(self.work)
        with self.assertRaises(ValueError):
            tool.tree_pin(package, files)

    def test_local_packages_have_no_downloads(self):
        folder = self.work / "google-cast-ios-sdk"
        target = folder / "LocalBinaries/X/GoogleCast.xcframework"
        target.mkdir(parents=True)
        dependency = self.work / "gtm-session-fetcher"
        dependency.mkdir()
        (dependency / "Package.swift").touch()
        text = ('      path: ".",\n      sources: ["GoogleCastDynamic.swift"],\n'
                '      path: ".",\n      sources: ["GoogleCastStatic.swift"],\n'
                '.package(url: "https://github.com/google/gtm-session-fetcher.git", .upToNextMajor(from: "3.0.0"))\n'
                '.binaryTarget(name: "X", url: "https://example.invalid/test", checksum: "' + "0" * 64 + '")')
        manifest = folder / "Package.swift"
        manifest.write_text(text)
        tool.local_manifest(folder, ["X"])
        self.assertNotIn("https://", manifest.read_text())
        self.assertIn('path: "../gtm-session-fetcher"', manifest.read_text())
        self.assertEqual(manifest.read_text().count('exclude: ["LocalBinaries"]'), 2)
        self.assertIn('path: "LocalBinaries/X/GoogleCast.xcframework"', manifest.read_text())
        manifest.write_text(text.replace('      path: ".",', '', 1))
        with self.assertRaises(ValueError):
            tool.local_manifest(folder, ["X"])

    def test_resolution_is_pinned_local_only_and_cannot_build_the_app(self):
        deps = self.work / "dependencies"
        folder = deps / "test"
        folder.mkdir(parents=True)
        manifest = folder / "Package.swift"
        manifest.write_bytes(b"fixture")
        files = {"test/Package.swift": tool.sha(manifest)}
        approved = hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()
        project = self.work / "LocalDependencies.xcodeproj"
        project.mkdir()
        pbx = project / "project.pbxproj"
        allowed = "\n".join("dependencies/" + name for name, _ in tool.PACKAGES.values())
        pbx.write_text(allowed)
        cache = self.work / "cache"
        with patch.object(tool, "write_project", return_value=project) as generate, \
                patch.object(tool, "MANIFESTS", approved), patch.object(subprocess, "run") as invoke:
            manifest.write_bytes(b"drift")
            with self.assertRaises(ValueError):
                tool.resolve_dependencies(self.work, cache)
            generate.assert_not_called()
            manifest.write_bytes(b"fixture")
            for forbidden in ("XCRemoteSwiftPackageReference", "shellScript", "../", "VortxEngine", "file.swift"):
                pbx.write_text(allowed + "\n" + forbidden)
                with self.assertRaises(ValueError):
                    tool.resolve_dependencies(self.work, cache)
            invoke.assert_not_called()
            pbx.write_text(allowed)
            tool.resolve_dependencies(self.work, cache)
            spec = generate.call_args.args[2]
            self.assertEqual(list(spec["targets"]), ["LocalDependencies"])
            self.assertNotIn("sources", spec["targets"]["LocalDependencies"])
            self.assertTrue(all(set(v) == {"path"} for v in spec["packages"].values()))
            command = invoke.call_args.args[0]
            self.assertEqual(command[-1], "-resolvePackageDependencies")
            self.assertNotIn("build", command)
            self.assertNotIn("archive", command)
            self.assertNotIn("-disable-sandbox", " ".join(map(str, command)))
            self.assertIn("-skipPackageUpdates", command)
            self.assertIn("CODE_SIGNING_ALLOWED=NO", command)
            self.assertEqual(invoke.call_args.kwargs["env"], tool.clean_env(self.work))

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "macOS sandbox required")
    def test_app_compilation_stays_sandboxed_including_sdk_macros(self):
        command = tool.build_command("local.xcodeproj", "cache", "debug", "VortXMac")
        with patch.object(tool, "darwin_temp", return_value=self.work), patch.object(subprocess, "run") as invoke:
            tool.run(self.work / "stage", *command)
            cmd = invoke.call_args.args[0]
            self.assertEqual(cmd[:2], ["/usr/bin/sandbox-exec", "-p"])
            self.assertIn("deny network-outbound", cmd[2])
            self.assertIn("deny file-read-data", cmd[2])
            self.assertIn("deny file-write*", cmd[2])
            self.assertEqual(cmd[3], "/usr/bin/xcodebuild")
            self.assertEqual(cmd[-2:], ["OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -disable-sandbox", "build"])
            with self.assertRaises(ValueError):
                tool.run(self.work, *command[:-1], "archive")
            invoke.assert_called_once()
        stage = self.work / "stage"
        stage.mkdir()
        temp = self.work / "temp"
        temp.mkdir()
        database = temp / "12345678-1234-ABCD-1234-123456789ABC"
        database.mkdir()
        other = database / "unrelated"
        other.write_text("private")
        with patch.object(tool, "darwin_temp", return_value=temp):
            profile = tool.sandbox(stage, (), compiler=True)
        prefix = ["/usr/bin/sandbox-exec", "-p", profile]
        subprocess.run([*prefix, "/usr/bin/touch", database / "assets.uicatalog"], check=True)
        icon = temp / ("Large-AppIcon-Scratch-" + database.name + ".xcassets")
        subprocess.run([*prefix, "/bin/mkdir", icon], check=True)
        subprocess.run([*prefix, "/usr/bin/touch", icon / "Contents.json"], check=True)
        for command in (["/bin/cat", other], ["/usr/bin/touch", other],
                        ["/bin/mkdir", temp / "Large-AppIcon-Scratch-unrelated.xcassets"],
                        ["/bin/mkdir", icon.with_suffix(".private")],
                        ["/usr/bin/touch", temp / "elsewhere"], ["/bin/rm", other]):
            with self.assertRaises(subprocess.CalledProcessError):
                subprocess.run(prefix + command, check=True, capture_output=True)
        self.assertEqual(other.read_text(), "private")

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "macOS seatbelt required")
    def test_real_sandbox_excludes_other_private_inputs_and_writes(self):
        folder = self.work / "scratch"
        folder.mkdir()
        (folder / "home").mkdir()
        (folder / "tmp").mkdir()
        outside = self.work / "unavailable"
        outside.write_text("fixture")
        for command in (("/bin/cat", outside), ("/usr/bin/touch", self.work / "write")):
            with self.assertRaises(subprocess.CalledProcessError):
                tool.run(folder, *command)
        self.assertFalse((self.work / "write").exists())
        self.assertEqual(tool.run(folder, "/bin/cat", outside, read=(outside,)), b"fixture")
        tool.run(folder, "/usr/bin/touch", folder / "output")
        self.assertTrue((folder / "output").is_file())

    @unittest.skipUnless(Path("/usr/bin/sandbox-exec").is_file(), "macOS sandbox required")
    def test_verifier_can_import_its_helper_without_reading_other_scripts(self):
        work = self.work / "verification"
        work.mkdir()
        for name in ("tmp", "home"):
            (work / name).mkdir()
        args = tool.argparse.Namespace(kit=self.work / "kit", record=self.work / "record",
                                       revision="c" * 40, record_sha256="f" * 64)
        with patch.object(subprocess, "run") as run:
            run.return_value.stdout = b"Local engine kit verified.\n"
            tool.verify_kit(args, work)
            cmd = run.call_args.args[0]
        check = subprocess.run(cmd, cwd=work, env=tool.clean_env(work), capture_output=True)
        self.assertEqual(check.returncode, 1)
        self.assertEqual(check.stderr, b"Compatibility record rejected.\n")
        other = subprocess.run([*cmd[:3], "/bin/cat", SCRIPT], cwd=work, capture_output=True)
        self.assertNotEqual(other.returncode, 0)

    def test_film_orders_is_one_regular_resource_without_redirects(self):
        path = self.work / tool.FILM_ORDERS
        path.parent.mkdir(parents=True)
        nearby = path.with_name("nearby.json")
        nearby.write_text("[]")
        with patch.object(tool, "ROOT", self.work):
            with self.assertRaises(ValueError):
                tool.film_orders_file()
            path.symlink_to(nearby)
            with self.assertRaises(ValueError):
                tool.film_orders_file()
            path.unlink()
            path.mkdir()
            with self.assertRaises(ValueError):
                tool.film_orders_file()
            path.rmdir()
            path.write_text("[]")
            self.assertEqual(tool.film_orders_file(), path)
            directory = path.parent.rename(path.parent.with_name("other"))
            path.parent.symlink_to(directory, target_is_directory=True)
            with self.assertRaises(ValueError):
                tool.film_orders_file()

    @unittest.skipUnless(Path("/usr/bin/ruby").is_file(), "system Ruby required")
    def test_current_app_spec_in_isolation(self):
        # Only read the retained YAML as data. All generated plists go to this test's own folder.
        ruby = 'require "yaml"; require "json"; print JSON.generate(YAML.safe_load(File.read(ARGV.fetch(0))))'
        config = json.loads(subprocess.check_output(["/usr/bin/ruby", "--disable-gems", "-e", ruby, tool.APP / "project.yml"]))
        kit = self.work / "kit"
        pins = {
            key.lower(): {"location": spec["url"], "state": {"version": spec["exactVersion"]}}
            for key, spec in config["packages"].items() if key in ("FFmpegBuild", "LibDovi", "SMBClient")
        }

        def make(packages):
            return tool.make_spec({**config, "packages": packages}, self.work, kit,
                                  self.work / "MPVKit-DVFEL", "f" * 40, pins)

        packages = config["packages"]
        for bad in (
            {**packages, "Other": {"path": "other"}},
            {**packages, "AetherEngine": {**packages["AetherEngine"], "traits": packages["AetherEngine"]["traits"][:-1]}},
            {**packages, "AetherEngine": {**packages["AetherEngine"], "traits": packages["AetherEngine"]["traits"] + ["TrueHDObjectAudio"]}},
            {**packages, "AetherEngine": {**packages["AetherEngine"], "traits": ["DualLayerDolbyVision"]}},
            {**packages, "AetherEngine": {**packages["AetherEngine"], "traits": ["TrueHDObjectAudio"]}},
            {**packages, "AetherEngine": {**packages["AetherEngine"], "traits": []}},
            {name: package for name, package in packages.items() if name != "LibDovi"},
            {**packages, "FFmpegBuild": {**packages["FFmpegBuild"], "exactVersion": "9.0.0"}},
            {**packages, "SMBClient": {**packages["SMBClient"], "url": "https://example.org/SMBClient"}},
        ):
            with self.assertRaisesRegex(ValueError, "local build refused"):
                make(bad)
        target = config["targets"]["VortXiOSNative"]
        orders = {"path": "../" + tool.FILM_ORDERS, "buildPhase": "resources"}
        index = target["sources"].index(orders)
        for bad in ("../webapp/src/lib/nearby.json", "../webapp/src/lib/../lib/filmOrders.json", "../CHANGELOG.md"):
            candidate = json.loads(json.dumps(config))
            candidate["targets"]["VortXiOSNative"]["sources"][index]["path"] = bad
            with self.assertRaisesRegex(ValueError, "local build refused"):
                tool.make_spec(candidate, self.work, kit, self.work / "MPVKit-DVFEL", "f" * 40, pins)
        result = make(packages)
        self.assertEqual(set(result["packages"]), {"MPVKit", "AetherEngine", "GoogleCast"})
        self.assertEqual(set(result["targets"]), set(tool.TARGETS) | set(tool.EXTRAS))
        self.assertEqual(set(result["schemes"]), set(tool.TARGETS))
        for name, dependency in result["packages"].items():
            if name == "AetherEngine":
                self.assertEqual(set(dependency), {"path", "traits"})
                self.assertEqual(dependency["traits"], ["DolbyVisionFelCurves", "DolbyVisionStillReshaping", "DTSXObjectAudio", "DualLayerDolbyVision"])
            else:
                self.assertEqual(set(dependency), {"path"})
        ids = set()
        for name, target in result["targets"].items():
            settings = target["settings"]["base"]
            self.assertEqual(settings["CODE_SIGNING_ALLOWED"], "NO")
            self.assertIn('test "$CONFIGURATION" = Debug', target["preBuildScripts"][0]["script"])
            ids.add(settings["PRODUCT_BUNDLE_IDENTIFIER"])
            if name not in tool.TARGETS:
                continue
            resources = [self.work / source["path"] for source in target["sources"] if source.get("buildPhase") == "resources"]
            self.assertEqual([path.resolve() for path in resources].count(tool.film_orders_file()), 1)
            uses = [entry["framework"] for entry in target["dependencies"] if "framework" in entry]
            self.assertEqual(uses, ["kit/VortxEngine.xcframework"])
            info = plistlib.loads((self.work / settings["INFOPLIST_FILE"]).read_bytes())
            self.assertTrue(info["VortXLocalContributor"])
            self.assertNotIn("VortXEdgeSecret", info)
            self.assertNotIn("archive", result["schemes"][name])
        self.assertEqual(ids, {row[0] for row in tool.TARGETS.values()} | set(tool.EXTRAS.values()))
        phase = result["targets"]["VortXMac"]["postBuildScripts"][0]
        self.assertEqual(phase["inputFiles"], [str(kit / "vortx-streaming-server")])
        self.assertIn(str(kit / "vortx-streaming-server"), phase["script"])
        self.assertNotIn("Vendor/VortxEngine.xcframework", json.dumps(result))
        self.assertNotIn("Vendor/vortx-streaming-server", json.dumps(result))


if __name__ == "__main__":
    unittest.main()
