"""Synthetic Android staging inputs. No NDK, Gradle, network or private engine required."""
import contextlib
import importlib.util
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


HERE = Path(__file__).resolve().parent
stage = load("stage", HERE.parent / "stage-contributor-android-engine.py")
fixture = load("fixture", HERE / "test_contributor_disclosure.py")


class AndroidStage(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name).resolve()
        self.work = root / "builds" / "recipe-1-12345678-abcd-abcd-abcd-123456789abc"
        self.inputs = self.work / "cargo-jni"
        self.output = self.work / "jniLibs"
        for abi in fixture.gate.ABIS:
            path = self.inputs / abi / stage.LIBRARY
            path.parent.mkdir(parents=True)
            path.write_bytes(b"private compilation output")
        self.ndk = root / "ndk"
        host = {"darwin": "darwin-x86_64", "linux": "linux-x86_64"}[sys.platform]
        self.tool = self.ndk / "toolchains/llvm/prebuilt" / host / "bin/llvm-strip"
        self.tool.parent.mkdir(parents=True)
        binary = self.tool.with_name("llvm-objcopy")
        binary.write_bytes(b"never executed")
        binary.chmod(0o700)
        self.tool.symlink_to(binary.name)
        self.metadata = self.ndk / "source.properties"
        self.metadata.write_text("Pkg.Revision = 30.0.16248370\n")
        self.denied = root / "deny"
        self.denied.write_bytes(b"fixture-restricted-text\n")
        self.denied.chmod(0o600)
        self.allowed = root / "allowed"
        self.allowed.write_text("{}")
        self.allowed.chmod(0o600)
        self.result = fixture.elf
        self.calls = []

    def strip(self, command, **kwargs):
        self.assertEqual([str(self.tool), "--strip-all", "--remove-section=.comment", "-o"], command[:4])
        output, source = map(Path, command[4:])
        abi = source.parent.name
        self.assertEqual(source, self.inputs / abi / stage.LIBRARY)
        self.assertEqual(output.parent.name, abi)
        self.assertEqual(set(kwargs["env"]), {"LC_ALL", "PATH"})
        self.assertTrue(kwargs["check"])
        self.calls.append(abi)
        output.write_bytes(self.result(abi))

    def invoke(self, success=False):
        log = io.StringIO()
        with patch.object(stage, "BUILDS", self.work.parent), patch.object(stage.subprocess, "run", self.strip), \
                contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
            code = stage.main(["--work", str(self.work), "--ndk", str(self.ndk), "--denylist", str(self.denied),
                               "--allowlist", str(self.allowed)])
        self.assertEqual(0 if success else 1, code)
        self.assertNotIn(str(self.work), log.getvalue())
        self.assertNotIn("fixture-restricted-text", log.getvalue())

    def test_only_checked_stripped_outputs_appear_and_no_reuse(self):
        self.invoke(True)
        self.assertEqual(sorted(fixture.gate.ABIS), self.calls)
        for abi in self.calls:
            self.assertEqual(fixture.elf(abi), (self.output / abi / stage.LIBRARY).read_bytes())
            self.assertEqual(b"private compilation output", (self.inputs / abi / stage.LIBRARY).read_bytes())
        self.invoke()
        self.assertEqual(3, len(self.calls))

    def test_last_bad_abi_never_publishes_even_a_partial_tree(self):
        for data in (fixture.elf("arm64-v8a"), fixture.elf("x86_64", omit=b"nativeRecoverV1"),
                     fixture.elf("x86_64", section=b".comment"), fixture.elf("x86_64", section=b".symtab"),
                     fixture.elf("x86_64", extra=[(b"unapproved", 0x12)]),
                     fixture.elf("x86_64") + b"fixture-restricted-text"):
            self.result = lambda abi: data if abi == "x86_64" else fixture.elf(abi)
            self.invoke()
            self.assertFalse(self.output.exists())
        self.assertEqual(18, len(self.calls))

    def test_missing_private_proof_or_wrong_ndk_blocks_tools(self):
        self.allowed.chmod(0o644)
        self.invoke()
        self.allowed.chmod(0o600)
        self.metadata.write_text("Pkg.Revision = 0\n")
        self.invoke()
        self.assertFalse(self.calls)
        self.assertFalse(self.output.exists())

    def test_unknown_or_linked_input_refused_before_tool(self):
        extra = self.inputs / "unexpected"
        extra.mkdir()
        self.invoke()
        extra.rmdir()
        raw = self.inputs / "x86_64" / stage.LIBRARY
        raw.unlink()
        raw.symlink_to(self.denied)
        self.invoke()
        self.assertFalse(self.calls)
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()
