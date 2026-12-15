#!/usr/bin/env python3
"""Offline, disposable Android JNI link check. Use python3 -IB with an independently
pinned local kit and a trusted local NDK. No Gradle, installation, packaging or execution
of the library. This proves symbol resolution only, not JVM or runtime compatibility.
"""
import argparse
import hashlib
import importlib.util
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))
import contributor_bundle as bundle

spec = importlib.util.spec_from_file_location("exports", SCRIPTS / "verify-contributor-disclosure.py")
exports = importlib.util.module_from_spec(spec)
spec.loader.exec_module(exports)

ENGINE = SCRIPTS.parent / "android/app/src/main/kotlin/com/vortx/android/engine"
LIB = "libvortx_ffi.so"
TARGETS = {"arm64-v8a": "aarch64-linux-android26", "armeabi-v7a": "armv7a-linux-androideabi26",
           "x86_64": "x86_64-linux-android26"}
NDK = "30.0.16248370"
# SHA-256 of the reviewed single-line external declarations, in source order with LF.
# Short JNI names do not encode parameter or return types. Require review on drift.
SURFACES = {"VortxCore": "8d844dd27849d4f45c01d0a0fd952337ad928b6b8ebf3ab43ddd0e0c28b84090",
            "VortxServer": "a76930c36eabbcdd3c6d1912a72cf41265af0f251378ff51f7db906e7ddf8727"}
TYPES = {"Long": "jlong", "Int": "jint", "Boolean": "jboolean", "String": "jstring",
         "ByteArray": "jbyteArray", "NativeOwnerHistoryVerifier": "jobject", None: "void"}


def declarations():
    lines = ["#include <jni.h>"]
    names = set()
    for owner, pin in SURFACES.items():
        path = ENGINE / (owner + ".kt")
        exports.check(path.resolve(strict=True) == path)
        text = re.sub(r"/\*.*?\*/|//[^\n]*", "", path.read_text(encoding="utf-8"), flags=re.S)
        exports.check(text.startswith("package com.vortx.android.engine\n")
                      and text.count(f"\nobject {owner} {{\n") == 1
                      and text.count('System.loadLibrary("vortx_ffi")') == 1 and "@Jvm" not in text)
        methods = [line for line in text.splitlines() if re.search(r"\bexternal\b", line)]
        exports.check(hashlib.sha256(("\n".join(methods) + "\n").encode()).hexdigest() == pin)
        for line in methods:
            method, params, ret = re.fullmatch(r"    external fun (\w+)\((.*?)\)(?:: (\w+)\??)?", line).groups()
            name = f"Java_com_vortx_android_engine_{owner}_{method}"
            args = ["JNIEnv *", "jobject"] + [TYPES[p.split(": ")[1]] for p in params.split(", ") if p]
            names.add(name.encode("ascii"))
            lines.append(f"extern {TYPES[ret]} JNICALL {name}({', '.join(args)});")
            lines.append(f"__typeof__(&{name}) const reference_{len(names)} = &{name};")
    exports.check(names == exports.JNI)
    return ("\n".join(lines) + "\n").encode("ascii")


def tools(ndk):
    root = Path(ndk)
    exports.check(root.is_absolute() and str(root) == ndk and root.resolve(strict=True) == root)
    metadata = exports.inspect_file(root / "source.properties", bundle.MIB).decode()
    exports.check([line.partition("=")[2].strip() for line in metadata.splitlines()
                   if line.partition("=")[0].strip() == "Pkg.Revision"] == [NDK])
    host = {"darwin": "darwin-x86_64", "linux": "linux-x86_64"}[sys.platform]
    folder = root / "toolchains/llvm/prebuilt" / host / "bin"
    exports.check(folder.resolve(strict=True) == folder)
    for name in ("clang", "ld.lld", "llvm-readelf"):
        tool = folder / name
        exports.check(tool.resolve(strict=True).parent == folder and tool.is_file() and os.access(tool, os.X_OK))
    return folder


def verify(args, kit):
    result = subprocess.run(
        [sys.executable, "-IB", str(SCRIPTS / "verify-local-engine-kit.py"), "--platform", "android",
         "--kit", kit, "--record", args.record, "--record-sha256", args.record_sha256, "--revision", args.revision],
        cwd=SCRIPTS, env={"LC_ALL": "C"}, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, check=True, timeout=180)
    exports.check(result.stdout == b"Local engine kit verified.\n")


def snapshot(kit, copy):
    # Never link directly from a mutable user directory. Preserve licence and notices,
    # rechecking the complete private copy against the same independent record.
    copy.mkdir(mode=0o700)
    with bundle.directory(kit) as folder:
        for name, stream, size in bundle.tree_members(folder, bundle.layout("android")):
            exports.check(0 < size <= min(bundle.limit(name), 384 * bundle.MIB))
            path = copy / name
            path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            with path.open("xb") as out:
                os.fchmod(out.fileno(), bundle.mode(name))
                while size:
                    chunk = stream.read(min(size, bundle.MIB))
                    exports.check(chunk)
                    out.write(chunk)
                    size -= len(chunk)


def inspect_link(report):
    needed = re.findall(rb"\(NEEDED\).*\[([^\]]+)\]", report)
    imports = [line.split()[3:] for line in report.splitlines() if re.search(rb"\bUND\s+\S", line)]
    exports.check(needed == [LIB.encode()] and len(imports) == len(exports.JNI)
                  and all(row[:-1] == [b"FUNC", b"GLOBAL", b"DEFAULT", b"UND"] for row in imports)
                  and {row[-1] for row in imports} == exports.JNI)


def link(folder, work, kit, abi, source):
    path = kit / "jniLibs" / abi
    exports.elf(exports.inspect_file(path / LIB, 384 * bundle.MIB), abi, {"android_exports": set()})
    obj, probe = work / (abi + ".o"), work / (abi + ".so")
    env = {"LC_ALL": "C", "HOME": str(work), "TMPDIR": str(work)}

    def run(tool, *flags, data=None, cwd=work):
        return subprocess.run([str(folder / tool), *map(str, flags)], cwd=cwd, env=env, input=data,
                              stdin=None if data else subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, check=True, timeout=120).stdout

    run("clang", "--no-default-config", "--target=" + TARGETS[abi], "-x", "c", "-fPIC", "-c",
        "-ffreestanding", "-fno-stack-protector", "-o", obj, "-", data=source)
    # Give lld one explicit DSO by basename. No library search, fallback directory or host runtime.
    run("ld.lld", "-shared", "-z", "defs", "-z", "now", "--fatal-warnings",
        "-o", probe, obj, LIB, cwd=path)
    inspect_link(run("llvm-readelf", "--wide", "--dyn-syms", "--dynamic", probe))


def check(args):
    verify(args, args.kit)
    folder, source = tools(args.ndk), declarations()
    exports.check(TARGETS.keys() == bundle.ANDROID_ABIS.keys())
    with tempfile.TemporaryDirectory(prefix=".vortx-link-", dir=Path(args.kit).parent) as scratch:
        work = Path(scratch)
        kit = work / "kit"
        snapshot(args.kit, kit)
        for abi in TARGETS:
            verify(args, str(kit))
            link(folder, work, kit, abi, source)
        verify(args, str(kit))
        verify(args, args.kit)
        exports.check(source == declarations())


class Once(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if hasattr(namespace, self.dest):
            parser.error("duplicate input")
        setattr(namespace, self.dest, values)


def main(argv=None):
    parser = bundle.BundleParser(description=__doc__, allow_abbrev=False, argument_default=argparse.SUPPRESS)
    for name in ("kit", "record", "record-sha256", "revision", "ndk"):
        parser.add_argument("--" + name, required=True, action=Once)
    args = parser.parse_args(argv)
    try:
        check(args)
    except Exception:
        print("Android JNI link refused. Check the kit, independent pins, app declarations and pinned NDK.",
              file=sys.stderr)
        return 1
    print("Android JNI linked for arm64-v8a, armeabi-v7a and x86_64. No app built or launched.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
