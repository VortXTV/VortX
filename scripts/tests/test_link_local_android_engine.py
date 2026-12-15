"""Use python3 -IB with optional --ndk ABSOLUTE_DIRECTORY for an actual disposable
NDK link of synthetic functions. No kit, provider keys, Android device or Gradle required.
"""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import test_contributor_bundle as fixture
import test_contributor_disclosure as symbols

spec = importlib.util.spec_from_file_location("link", HERE.parent / "link-local-android-engine.py")
link = importlib.util.module_from_spec(spec)
spec.loader.exec_module(link)
REAL_RUN = subprocess.run
REPORT = (b"  0x01 (NEEDED) Shared library: [libvortx_ffi.so]\n"
          + b"".join(b"   1: 00000000 0 FUNC GLOBAL DEFAULT UND " + name + b"\n"
                     for name in sorted(symbols.gate.JNI)))


def synthetic(abi, omit=b""):
    # Combine the archive fixture's Android program table and the disclosure fixture's
    # dynamic symbols. These synthetic shapes must never be handed to the real linker.
    data = bytearray(symbols.elf(abi, omit=omit))
    wide = fixture.ABIS[abi][0] == 2
    size, stride, word = (64, 56, "<Q") if wide else (52, 32, "<I")
    struct.pack_into(word, data, 32 if wide else 28, len(data))
    struct.pack_into("<HH", data, 54 if wide else 42, stride, 3)
    table = bytearray(fixture.elf(*fixture.ABIS[abi])[size:])
    struct.pack_into(word, table, 2 * stride + struct.calcsize(word), len(data) + 3 * stride)
    return data + table


class AndroidLink(unittest.TestCase):
    def setUp(self):
        self.source = fixture.ContributorBundleTests()
        self.source.setUp()
        self.addCleanup(self.source.doCleanups)
        self.base = self.source.directory
        self.kit = self.base / "external kit"
        self.record = self.base / "record.json"
        self.ndk = self.base / "ndk"
        host = {"darwin": "darwin-x86_64", "linux": "linux-x86_64"}[sys.platform]
        self.tools = self.ndk / "toolchains/llvm/prebuilt" / host / "bin"
        self.tools.mkdir(parents=True)
        for name in ("clang", "ld.lld", "llvm-readelf"):
            tool = self.tools / name
            tool.write_bytes(b"never executed")
            tool.chmod(0o700)
        self.metadata = self.ndk / "source.properties"
        self.metadata.write_text("Pkg.Revision = 30.0.16248370\n")
        self.calls, self.verifications = [], []
        self.report = REPORT

    def prepare(self, library=synthetic):
        # Exercise the real producer's receipt, pack and unpack and the common consumption CLI.
        src = self.source
        src.tree()
        for abi in fixture.ABIS:
            (src.root / "jniLibs" / abi / link.LIB).write_bytes(library(abi))
        src.receipt.unlink()
        src.receipt.write_text(src.cli("receipt", src.root), encoding="ascii")
        src.pack()
        src.cli("unpack", src.asset, "--output", self.kit, "--sha256", src.pin)
        data = dict(schema=1, recipe=1, platform="android", engine_revision=fixture.REVISION,
                    archive_sha256=src.pin, receipt_sha256=fixture.digest(src.receipt.read_bytes()),
                    marker_sha256=fixture.digest(fixture.MARKER), license_sha256=fixture.digest(fixture.LICENSE),
                    notices_sha256=fixture.digest(fixture.NOTICES))
        self.record.write_bytes(json.dumps(data).encode())
        self.pin = fixture.digest(self.record.read_bytes())

    def argv(self):
        return ["--ndk", str(self.ndk), "--kit", str(self.kit), "--record", str(self.record),
                "--record-sha256", self.pin, "--revision", fixture.REVISION]

    def invoke(self, command, **kwargs):
        if command[0] == sys.executable:
            self.verifications.append(command)
            return REAL_RUN(command, **kwargs)
        self.calls.append((command, kwargs))
        return subprocess.CompletedProcess(command, 0, self.report)

    def run_cli(self, ok=False, argv=None):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
                patch.object(link.subprocess, "run", self.invoke):
            result = link.main(argv or self.argv())
        self.assertEqual(result, 0 if ok else 1, err.getvalue())
        self.assertNotIn(str(self.base), out.getvalue() + err.getvalue())
        self.assertEqual(bool(out.getvalue()), ok)
        self.assertEqual(list(self.base.glob(".vortx-link-*")), [])

    def test_all_imports_all_targets_clean_env_fresh_verifier_and_no_shipping_tools(self):
        self.prepare()
        before = {f: f.read_bytes() for f in self.kit.rglob("*") if f.is_file()}
        with patch.dict(os.environ, {"VORTX_KEYSTORE_PATH": "poison", "VORTX_CORE_DIR": "poison",
                                     "TRAKT_CLIENT_SECRET": "poison", "LIBRARY_PATH": "poison"}):
            self.run_cli(True)
        self.assertEqual(len(self.calls), 9)
        self.assertEqual(len(self.verifications), 6)
        for check in self.verifications:
            self.assertEqual(check[1:3], ["-IB", str(HERE.parent / "verify-local-engine-kit.py")])
            self.assertEqual(check[3:5], ["--platform", "android"])
            self.assertEqual(check[7:], self.argv()[4:])
        for index, (abi, target) in enumerate(link.TARGETS.items()):
            (compile_cmd, compile_args), (ld, ld_args), (read, _) = self.calls[index * 3:index * 3 + 3]
            self.assertEqual([Path(x[0]).name for x in (compile_cmd, ld, read)], ["clang", "ld.lld", "llvm-readelf"])
            self.assertIn("--target=" + target, compile_cmd)
            self.assertTrue(all(b"&" + name + b";" in compile_args["input"] for name in symbols.gate.JNI))
            self.assertIn("defs", ld)
            self.assertEqual(ld[-1], link.LIB)
            root = Path(self.verifications[index + 1][6])
            self.assertNotEqual(root, self.kit)
            self.assertEqual(ld_args["cwd"], root / "jniLibs" / abi)
        self.assertTrue(all(set(kw["env"]) == {"HOME", "TMPDIR", "LC_ALL"} for _, kw in self.calls))
        self.assertEqual(before, {f: f.read_bytes() for f in self.kit.rglob("*") if f.is_file()})

    def test_invalid_or_stale_kit_rejected_even_after_previous_success(self):
        self.prepare()
        self.run_cli(True)
        self.calls.clear()
        self.run_cli(argv=self.argv()[:-1] + ["f" * 40])
        self.run_cli(argv=self.argv()[:-3] + ["f" * 64] + self.argv()[-2:])
        lib = self.kit / "jniLibs/arm64-v8a" / link.LIB
        lib.write_bytes(lib.read_bytes() + b"changed")
        self.run_cli()
        self.assertFalse(self.calls)

    def test_source_changed_during_snapshot_cannot_reach_the_toolchain(self):
        self.prepare()
        copy = link.snapshot

        def replace(kit, destination):
            copy(kit, destination)
            (destination / "jniLibs/x86_64" / link.LIB).write_bytes(b"stale")

        with patch.object(link, "snapshot", replace):
            self.run_cli()
        self.assertFalse(self.calls)

    def test_second_server_entry_is_required_even_with_a_pinned_receipt(self):
        self.prepare(lambda abi: synthetic(abi, b"RecoverV1"))
        self.run_cli()
        self.assertEqual(len(self.verifications), 2)
        self.assertFalse(self.calls)

    def test_app_signature_or_ndk_drift_cannot_use_cached_output(self):
        self.prepare()
        app = self.base / "declarations"
        app.mkdir()
        for name in link.SURFACES:
            path = link.ENGINE / (name + ".kt")
            (app / path.name).write_text(path.read_text().replace("original: ByteArray", "original: String"))
        with patch.object(link, "ENGINE", app):
            self.run_cli()
        self.metadata.write_text("Pkg.Revision = 27.0.12077973\n")
        self.run_cli()
        self.assertFalse(self.calls)

    def test_failed_or_wrong_final_link_refuses_and_removes_private_copy(self):
        self.prepare()
        self.report = REPORT.replace(b"libvortx_ffi.so", b"cached.so")
        self.run_cli()
        self.assertEqual(len(self.calls), 3)
        self.report = REPORT.replace(b"nativeProtectedV1", b"nativeOther")
        self.run_cli()
        self.assertEqual(len(self.calls), 6)
        self.report = REPORT.replace(b"FUNC GLOBAL", b"OBJECT GLOBAL")
        self.run_cli()
        self.assertEqual(len(self.calls), 9)

    def test_mixed_and_duplicate_commands_do_not_enter_the_verifier(self):
        for extra in (["--kit", "/second"], ["--revision", "a" * 40], ["assembleRelease"], ["--fetch"]):
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()), \
                    patch.object(link, "verify") as verify:
                link.main(["--kit", "/one", "--record", "/receipt", "--revision", "b" * 40,
                           "--ndk", "/ndk", "--record-sha256", "d" * 64] + extra)
            verify.assert_not_called()


if __name__ == "__main__":
    if sys.argv[1:2] == ["--ndk"]:
        ndk = sys.argv.pop(2)
        sys.argv.pop(1)

        def actual_link(self):
            folder = link.tools(ndk)
            strip = folder / "llvm-strip"
            self.assertEqual(strip.resolve(strict=True).parent, folder)
            source = b"\n".join(b"void " + name + b"(void) {}" for name in sorted(symbols.gate.JNI))
            options = dict(cwd=self.base, env={"HOME": str(self.base), "TMPDIR": str(self.base), "LC_ALL": "C"},
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120, check=True)

            def library(abi):
                path = self.base / (abi + ".so")
                REAL_RUN([folder / "clang", "--no-default-config", "--target=" + link.TARGETS[abi],
                          "-shared", "-Wl,-soname," + link.LIB, "-fPIC", "-x", "c", "-", "-o", path],
                         input=source, **options)
                REAL_RUN([strip, "--strip-all", "--remove-section=.comment", path], **options)
                return path.read_bytes()

            self.prepare(library)
            self.ndk = ndk
            REAL_RUN([sys.executable, "-IB", HERE.parent / "link-local-android-engine.py", *self.argv()], **options)
            self.assertFalse(list(self.base.glob(".vortx-link-*")))

        AndroidLink.test_explicit_local_ndk_link_only = actual_link
    unittest.main()
