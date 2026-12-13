"""Offline synthetic NDK reports and ELF fixtures for local contributor relinking."""
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import subprocess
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
link = load("relink", HERE.parent / "link-contributor-android-engine.py")
fixture = load("fixture", HERE / "test_contributor_disclosure.py")
JNI = sorted(name.decode("ascii") for name in fixture.gate.JNI)
LIBRARY = "libvortx_ffi.so"
DYNAMIC = """\
  0x00000001 (NEEDED)    Shared library: [libdl.so]
  0x00000001 (NEEDED)    Shared library: [libc.so]
"""
REPORT = DYNAMIC + """\
  0x0000000e (SONAME)    Library soname: [libvortx_ffi.so]
  0x0000001e (FLAGS)     BIND_NOW
  LOAD      0x0000 0x4000 0x4000 0x0100 0x0200 R E 0x4000
  LOAD      0x0200 0x8200 0x8200 0x0100 0x3e00 RW 0x4000
  GNU_RELRO 0x0200 0x8200 0x8200 0x0100 0x3e00 R 0x1
  GNU_STACK 0x0000 0x0000 0x0000 0x0000 0x0000 RW 0x0
Symbol table '.dynsym' contains 27 entries:
   Num:    Value  Size Type    Bind   Vis       Ndx Name
     0: 00000000     0 NOTYPE  LOCAL  DEFAULT   UND
     1: 00000000     0 FUNC    GLOBAL DEFAULT   UND close@LIBC (2)
""" + "".join(f" {i}: 000040c0 64 FUNC GLOBAL DEFAULT 5 {name}\n" for i, name in enumerate(JNI, 2))


class ContributorRelink(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name).resolve()
        self.work = root / "builds/recipe-1-11111111-2222-3333-4444-555555555555"
        self.out = self.work.with_name("recipe-1-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        self.ndk = root / "ndk"
        host = {"darwin": "darwin-x86_64", "linux": "linux-x86_64"}[sys.platform]
        self.tools = self.ndk / "toolchains/llvm/prebuilt" / host / "bin"
        self.tools.mkdir(parents=True)
        for name, real in (("llvm-strip", "llvm-objcopy"), ("llvm-readelf", "llvm-readobj"),
                           ("clang", "clang-21"), ("ld.lld", "lld")):
            binary = self.tools / real
            binary.write_bytes(b"never executed")
            binary.chmod(0o700)
            (self.tools / name).symlink_to(real)
        self.metadata = self.ndk / "source.properties"
        self.metadata.write_text("Pkg.Revision = 30.0.16248370\n")
        self.archives = {}
        for abi, (triple, _, sysroot) in link.TARGETS.items():
            library = self.work / "cargo-jni" / abi / LIBRARY
            library.parent.mkdir(parents=True)
            library.write_bytes(fixture.elf(abi, extra=[(b"vortx_init_runtime", 0x12)]))
            archive = self.work / "target" / triple / "release/libvortx_ffi.a"
            archive.parent.mkdir(parents=True)
            archive.write_bytes(b"!<arch>\n" + abi.encode())
            os.link(archive, archive.parent / "original.a")
            self.archives[abi] = archive
            stubs = self.tools.parent / "sysroot/usr/lib" / sysroot / "26"
            stubs.mkdir(parents=True)
            for name in ("libdl.so", "libc.so"):
                (stubs / name).write_bytes(fixture.elf(abi))
        self.calls = []
        self.dynamic = DYNAMIC
        self.raw_report = REPORT
        self.stripped_report = REPORT
        self.strip_bytes = fixture.elf
        self.mutate = None

    def fake_ndk(self, cmd, **options):
        self.assertEqual(set(options["env"]), {"LC_ALL", "PATH", "TMPDIR"})
        self.assertTrue(options["check"])
        self.assertEqual(Path(cmd[0]).parent, self.tools)
        name = Path(cmd[0]).name
        if name == "clang":
            raw = Path(cmd[-1])
            abi = raw.parent.name
            self.calls.append(abi)
            self.assertIn("--target=" + link.TARGETS[abi][1] + "26", cmd)
            self.assertEqual([str(self.archives[abi])], [word for word in cmd if word.endswith(".a")])
            self.assertEqual(["libdl.so", "libc.so"], [Path(word).name for word in cmd if "/26/" in word])
            self.assertNotIn("whole-archive", " ".join(cmd))
            for flag in ("--no-undefined", "--no-undefined-version", "--fatal-warnings", "--gc-sections",
                         "relro", "now", "noexecstack", "defs", "text", "max-page-size=16384", "common-page-size=16384"):
                self.assertIn(flag, {item for word in cmd for item in word.split(",")})
            self.assertEqual([f"-Wl,--undefined={key}" for key in JNI],
                             [word for word in cmd if word.startswith("-Wl,--undefined=")])
            script = Path(cmd[cmd.index("-Xlinker") + 1].split("=", 1)[1])
            self.assertEqual(["{", "global:"] + [key + ";" for key in JNI] + ["local:", "*;", "};"],
                             script.read_text().split())
            if self.mutate:
                self.mutate(abi)
            raw.write_bytes(fixture.elf(abi, section=b".comment"))
        elif name == "llvm-strip":
            self.assertEqual(cmd[1:4], ["--strip-all", "--remove-section=.comment", "-o"])
            Path(cmd[-2]).write_bytes(self.strip_bytes(Path(cmd[-1]).parent.name))
        else:
            self.assertEqual(name, "llvm-readelf")
            original = Path(cmd[-1]).is_relative_to(self.work)
            report = self.dynamic if original else self.raw_report if Path(cmd[-1]).name == LIBRARY else self.stripped_report
            if not original:
                self.assertIn("--dyn-syms", cmd)
                self.assertIn("--program-headers", cmd)
            return subprocess.CompletedProcess(cmd, 0, stdout=report.encode())
        return subprocess.CompletedProcess(cmd, 0, stdout=b"")

    def invoke(self, success=False, output=None):
        log = io.StringIO()
        with patch.object(link.stage, "BUILDS", self.work.parent), patch.object(link.subprocess, "run", self.fake_ndk), \
                contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
            code = link.main(["--work", str(self.work), "--output", str(output or self.out), "--ndk", str(self.ndk)])
        self.assertEqual(0 if success else 1, code, log.getvalue())
        self.assertNotIn(str(self.work), log.getvalue())
        self.assertNotIn("private-link-diagnostic", log.getvalue())

    def test_only_three_fresh_raw_outputs_and_original_unchanged(self):
        self.invoke(True)
        self.assertEqual(sorted(self.calls), sorted(fixture.gate.ABIS))
        self.assertEqual([self.out / "cargo-jni"], list(self.out.iterdir()))
        for abi in self.calls:
            self.assertEqual(fixture.elf(abi, section=b".comment"), (self.out / "cargo-jni" / abi / LIBRARY).read_bytes())
            self.assertIn(b"vortx_init_runtime", (self.work / "cargo-jni" / abi / LIBRARY).read_bytes())
        self.invoke()
        self.assertEqual(len(self.calls), 3)

    def test_both_reports_require_exactly_the_reviewed_jni(self):
        for key in ("raw_report", "stripped_report"):
            for bad in (REPORT.replace(JNI[0], "vortx_init_runtime"), REPORT.replace(JNI[0], JNI[1]),
                        REPORT.replace("27 entries", "28 entries") + "27: 00004004 32 FUNC GLOBAL DEFAULT 5 unexpected\n",
                        REPORT.replace("close@LIBC", "Java_unresolved"), REPORT.replace("FUNC GLOBAL", "OBJECT GLOBAL")):
                setattr(self, key, bad)
                self.invoke()
                self.assertFalse(self.out.exists())
            setattr(self, key, REPORT)

    def test_each_jni_must_reside_in_file_backed_executable_load(self):
        for before, after in (("R E", "R"), ("0x0100 0x0200 R E", "0x0000 0x0200 R E"),
                              ("0x0100 0x0200 R E", "0x0100 0x0080 R E"),
                              ("0x0000 0x4000 0x4000", "0x4000 0x4000 0x4000"),
                              ("000040c0 64", "00003ffc 4"), ("000040c0 64", "00004100 4"),
                              ("000040c0 64", "00008200 4"), ("000040c0 64", "000040c0 65"),
                              ("000040c0 64", "00004100 0")):
            for key in ("raw_report", "stripped_report"):
                setattr(self, key, REPORT.replace(before, after, 1))
                self.invoke()
                self.assertFalse(self.out.exists())
                setattr(self, key, REPORT)

    def test_thumb_bit_only_for_arm32_and_never_past_file_bytes(self):
        def check(abi, report):
            link.verify_report(report, ["libdl.so", "libc.so"], JNI, abi, 1024, fixture.gate)

        thumb = REPORT.replace("000040c0 64", "000040c1 64")
        check("armeabi-v7a", thumb)
        check("x86_64", REPORT.replace("000040c0 64", "000040ff 0"))
        for abi in ("arm64-v8a", "x86_64"):
            with self.assertRaises(fixture.gate.Rejected):
                check(abi, thumb)
        with self.assertRaises(fixture.gate.Rejected):
            check("armeabi-v7a", REPORT.replace("000040c0 64", "00004101 1"))

    def test_bad_hardening_or_dependency_drift_fails_closed(self):
        for before, after in (("BIND_NOW", "NONE"), ("R E", "RWE"), ("GNU_RELRO", "NOTE"),
                              ("0x4000", "0x1000"), ("RW 0x0", "RWE 0x0"), ("libdl.so", "libm.so"),
                              ("(FLAGS)", "(TEXTREL)"), ("libvortx_ffi.so", "other.so")):
            self.raw_report = REPORT.replace(before, after)
            self.invoke()
            self.assertFalse(self.out.exists())

    def test_no_arbitrary_dependency_or_non_api_stub(self):
        for value in ("../../external.so", "libcustom.so", "libdl.a", "libc.so"):
            self.dynamic = DYNAMIC.replace("libdl.so", value)
            self.invoke()
        self.assertFalse(self.calls)

    def test_no_overwrite_bad_ndk_or_noncanonical_archive(self):
        self.invoke(output=self.work)
        self.invoke(output=self.work.parent.parent / self.out.name)
        self.out.symlink_to(self.work)
        self.invoke()
        self.out.unlink()
        self.metadata.write_text("Pkg.Revision = 0\n")
        self.invoke()
        self.metadata.write_text("Pkg.Revision = 30.0.16248370\n")
        archive = self.archives["arm64-v8a"]
        archive.write_bytes(b"!<thin>\nexternal")
        self.invoke()
        archive.unlink()
        archive.symlink_to(self.archives["x86_64"])
        self.invoke()
        self.assertFalse(self.calls)

    def test_changed_first_archive_or_bad_final_preview_cannot_publish(self):
        def mutate(abi):
            if abi == "x86_64":
                self.archives["arm64-v8a"].write_bytes(b"!<arch>\nchanged")

        self.mutate = mutate
        self.invoke()
        self.assertFalse(self.out.exists())
        self.mutate = None
        self.strip_bytes = lambda abi: fixture.elf(abi, extra=[(b"vortx_init_runtime", 0x12)] if abi == "x86_64" else [])
        self.invoke()
        self.assertEqual(len(self.calls), 6)
        self.assertFalse(self.out.exists())

    def test_no_linker_diagnostics_or_partial_output(self):
        def fail(abi):
            if abi == "x86_64":
                raise subprocess.CalledProcessError(1, "private-link-diagnostic")

        self.mutate = fail
        self.invoke()
        self.assertEqual(len(self.calls), 3)
        self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
