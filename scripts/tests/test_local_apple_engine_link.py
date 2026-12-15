#!/usr/bin/env python3
"""Synthetic command and binary contracts. No SDK, kit or tool execution."""
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "check-local-apple-engine-link.py"
SPEC = importlib.util.spec_from_file_location("apple_probe", SCRIPT)
LINK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(LINK)


def dylib(identity, platform, floor, extra=b""):
    name = identity.encode() + b"\0"
    name += b"\0" * (-len(name) % 8)
    commands = (struct.pack("<6I", 0x32, 24, platform, floor << 16, 0, 0) +
                struct.pack("<6I", 0xD, 24 + len(name), 24, 0, 0, 0) + name + extra)
    return struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 6, 2 + bool(extra), len(commands), 0, 0) + commands


class AppleProbeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        base = Path(temp.name).resolve()
        self.kit, self.record, self.scratch = base / "fixture kit", base / "record", base / "scratch"
        self.record.write_bytes(b"fixture")
        self.scratch.mkdir(mode=0o700)
        for group in LINK.APPLE.ENGINE_SLICES.values():
            directory = self.kit / "VortxEngine.xcframework" / group
            headers = directory / "Headers/vortx"
            headers.mkdir(parents=True)
            for path in (directory / "libvortx_ffi.a", headers / "module.modulemap", headers / "vortx_ffi.h"):
                path.write_bytes(b"fixture")
        self.pins = ["--kit", str(self.kit), "--record", str(self.record),
                     "--record-sha256", "a" * 64, "--revision", "e" * 40]
        self.cli = self.pins + ["--scratch-root", str(self.scratch)]
        self.events, self.targets, self.ids = [], [], []
        self.failure = None
        self.sections = LINK.public_names()
        env = patch.dict(os.environ, {"TEST_CREDENTIAL": "must not propagate"}, clear=True)
        env.start()
        self.addCleanup(env.stop)
        runner = patch.object(LINK.subprocess, "run", side_effect=self.tool)
        runner.start()
        self.addCleanup(runner.stop)

    def tool(self, command, *, cwd, env, **kwargs):
        self.assertTrue(cwd.is_relative_to(self.scratch))
        self.assertEqual(str(cwd), env["HOME"])
        self.assertEqual(str(cwd), env["TMPDIR"])
        self.assertNotIn("TEST_CREDENTIAL", env)
        self.assertTrue(kwargs["check"])
        self.assertEqual(subprocess.DEVNULL, kwargs["stderr"])
        self.assertNotIn("shell", kwargs)
        if command[0] == sys.executable:
            self.assertEqual([sys.executable, "-IB", str(SCRIPT.with_name("verify-local-engine-kit.py")),
                              "--platform", "apple", *self.pins], list(command))
            self.events.append("verify")
            if self.failure == ("verify", self.events.count("verify")):
                raise subprocess.CalledProcessError(1, command)
            data = b"wrong receipt\n" if self.failure == "status" else b"Local engine kit verified.\n"
        else:
            self.assertEqual("/usr/bin/xcrun", command[0])
            data = self.xcrun(command, cwd)
        return subprocess.CompletedProcess(command, 0, data)

    def xcrun(self, command, work):
        archive_names = self.sections["macos" if work.name == "macos" else "ios-tvos"]
        names = self.sections["macos"] if work.name.endswith("-lite") else archive_names
        if command[-1] == "--show-sdk-path":
            self.events.append("sdk")
            return b"/fixture/Apple.sdk\n"
        if command[1] == "nm":
            self.events.append("nm")
            if command[2] == "-ju":
                return "".join("_" + name + "\n" for name in names).encode()
            self.assertEqual(("-m", "-gU"), command[2:4])
            selected = archive_names if command[-1].endswith(".a") else names
            if self.failure == "extra-export":
                selected = [*selected, "unexpected"]
            return "".join(f"0001 (__TEXT,__text) external _{name}\n" for name in selected).encode()
        self.assertEqual("swiftc", command[3])
        target = command[command.index("-target") + 1]
        if "-emit-object" in command:
            self.events.append("compile")
            self.assertEqual("6", command[command.index("-swift-version") + 1])
            self.assertIn("-strict-concurrency=complete", command)
            self.assertIn("-warnings-as-errors", command)
            source = (work / "Probe.swift").read_text()
            self.assertTrue(source.startswith("import VortxEngine\n"))
            self.assertEqual(names, [line.split()[3] for line in source.splitlines() if line.startswith(" case ")])
            (work / "Probe.o").write_bytes(b"object")
            return b""
        self.assertIn("-emit-library", command)
        self.assertIn("-no_adhoc_codesign", command)
        self.assertEqual("verify", self.events[-1])
        self.events.append("link")
        self.targets.append(target)
        product = Path(command[command.index("-o") + 1])
        identity = command[command.index("-install_name") + 2]
        self.assertEqual("@rpath/" + product.name, identity)
        self.ids.append(product.stem)
        archive = Path(next(arg for arg in command if arg.endswith(".a")))
        self.assertTrue(archive.is_relative_to(self.kit))
        platform, floor = {"iphoneos": (2, 16), "iphonesimulator": (7, 16), "macosx": (1, 14),
                           "appletvos": (3, 18), "appletvsimulator": (8, 18)}[command[2]]
        product.write_bytes(dylib(identity, platform, floor))
        self.assertEqual(["_" + name for name in names], (work / "exports.txt").read_text().splitlines())
        if self.failure == "changed-input":
            archive.write_bytes(b"replacement")
        if self.failure == "other-archive":
            archive = work / archive.name
        mapping = f"# Object files:\n[ 0] linker synthesized\n[ 1] {archive}(member.o)\n# Sections:\n# Symbols:\n"
        if self.failure == "dead":
            mapping += "# Dead Stripped Symbols:\n"
        index = 0 if self.failure == "unrelated" else 1
        mapping += "".join(f"0x1234 0x10 [ {index}] _{name}\n" for name in names)
        (work / "probe.map").write_text(mapping)
        return b""

    def invoke(self, expected=1):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(expected, LINK.main(self.cli))
        self.assertNotIn(str(self.kit), err.getvalue())
        self.assertEqual([], list(self.scratch.iterdir()))

    def test_all_unsigned_links_reverify_both_sides_and_cleanup(self):
        self.invoke(0)
        self.assertEqual(["arm64-apple-ios16.0", "arm64-apple-ios16.0-simulator", "arm64-apple-macos14.0",
                          "arm64-apple-tvos18.0", "arm64-apple-tvos18.0",
                          "arm64-apple-tvos18.0-simulator", "arm64-apple-tvos18.0-simulator"], self.targets)
        self.assertCountEqual(["com.stremiox.app.native-dev"] * 2 + ["com.stremiox.mac-dev"] +
                              ["com.stremiox.tv-dev", "com.stremiox.tv.lite-dev"] * 2, self.ids)
        for index, event in enumerate(self.events):
            if event == "link":
                self.assertEqual(["verify", "link", "verify"], self.events[index - 1:index + 2])

    def test_refusal_before_use_before_link_and_after_link(self):
        for failure, links in (("status", 0), (("verify", 1), 0), (("verify", 3), 0), (("verify", 4), 1)):
            with self.subTest(failure=failure):
                self.events.clear()
                self.failure = failure
                self.invoke()
                self.assertEqual(links, self.events.count("link"))
                self.assertEqual("verify", self.events[-1])

    def test_export_map_and_byte_mismatches_cannot_pass(self):
        for self.failure in ("extra-export", "other-archive", "unrelated", "dead", "changed-input"):
            with self.subTest(failure=self.failure):
                self.invoke()

    def test_refuse_wrong_identity_platform_floor_entry_and_signature(self):
        binary = self.scratch / "probe.dylib"
        for args in (("other", 2, 16), ("dev", 3, 16), ("dev", 2, 17),
                     ("dev", 2, 16, struct.pack("<II", 0x1D, 8)),
                     ("dev", 2, 16, struct.pack("<II", 0x80000028, 8))):
            with self.subTest(args=args), self.assertRaises(ValueError):
                binary.write_bytes(dylib(*args))
                LINK.check_product(binary, "ios", "dev")

    def test_refuse_overrides_unpinned_inputs_and_shared_scratch_before_tools(self):
        for key in ("XCODE_XCCONFIG_FILE", "VORTX_EDGE_SECRET", "PROVISIONING_PROFILE"):
            with patch.dict(os.environ, {key: "test"}):
                self.invoke()
        self.scratch.chmod(0o755)
        self.invoke()
        self.scratch.chmod(0o700)
        self.cli[self.cli.index("--revision") + 1] = "0" * 40
        self.invoke()
        self.assertEqual([], self.events)


if __name__ == "__main__":
    unittest.main()
