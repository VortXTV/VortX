#!/usr/bin/env python3
"""Strip one private Android recipe build for local review. This does not authorize distribution.

Run with python3 -I. --work is the exact recipe-1-* directory printed by the Gradle task.
Only its new jniLibs child can enter a candidate. The separate complete SDK disclosure check
still requires trusted license, notices, receipt, private policy and release inputs.
"""
import argparse
import importlib.util
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


SCRIPTS = Path(__file__).resolve().parent
BUILDS = SCRIPTS.parent / "android/app/build/contributor-engine"
NDK_REVISION = "30.0.16248370"
LIBRARY = "libvortx_ffi.so"


def disclosure():
    spec = importlib.util.spec_from_file_location("disclosure", SCRIPTS / "verify-contributor-disclosure.py")
    gate = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(gate)
    return gate


def strip_tool(ndk, gate):
    host = {"darwin": "darwin-x86_64", "linux": "linux-x86_64"}[sys.platform]
    gate.check(ndk.resolve(strict=True) == ndk and ndk.is_dir())
    metadata = gate.inspect_file(ndk / "source.properties", gate.MIB).decode("utf-8")
    revisions = [line.partition("=")[2].strip() for line in metadata.splitlines()
                 if line.partition("=")[0].strip() == "Pkg.Revision"]
    gate.check(revisions == [NDK_REVISION])
    tools = ndk / "toolchains/llvm/prebuilt" / host / "bin"
    strip = tools / "llvm-strip"
    # The NDK supplies llvm-strip as a relative link to llvm-objcopy in this same directory.
    gate.check(tools.resolve(strict=True) == tools and strip.resolve(strict=True).parent == tools
               and strip.is_file() and os.access(strip, os.X_OK))
    return strip


def stage(args):
    gate = disclosure()
    work = args.work
    gate.check(work.parent == BUILDS and re.fullmatch(r"recipe-1-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", work.name))
    gate.check(work.resolve(strict=True) == work and work.is_dir() and work.stat().st_uid == os.getuid())
    source = work / "cargo-jni"
    final = work / "jniLibs"
    gate.check(not os.path.lexists(final) and source.resolve(strict=True) == source)
    files = {f"{abi}/{LIBRARY}" for abi in gate.ABIS}
    before = gate.inventory(source, files)
    forbidden, allowed = gate.policies(args, work)
    strip = strip_tool(args.ndk, gate)
    # Never strip a Cargo input in place. No public-shaped directory exists on any failure.
    with tempfile.TemporaryDirectory(dir=work, prefix=".strip-") as scratch:
        candidate = Path(scratch) / "jniLibs"
        candidate.mkdir(mode=0o700)
        for abi in sorted(gate.ABIS):
            raw = source / abi / LIBRARY
            result = candidate / abi / LIBRARY
            gate.check(0 < raw.stat().st_size <= 384 * gate.MIB)
            result.parent.mkdir(mode=0o700)
            subprocess.run([str(strip), "--strip-all", "--remove-section=.comment", "-o", str(result), str(raw)],
                           env={"LC_ALL": "C", "PATH": os.defpath}, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120, check=True)
        after = gate.inventory(candidate, files)
        for abi in sorted(gate.ABIS):
            data = gate.inspect_file(candidate / abi / LIBRARY, 384 * gate.MIB)
            gate.elf(data, abi, allowed)
            gate.scan_bytes(data, forbidden, allowed, binary=True)
        gate.check(before == gate.inventory(source, files) and after == gate.inventory(candidate, files))
        gate.check(not os.path.lexists(final))
        candidate.rename(final)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--ndk", type=Path, required=True)
    parser.add_argument("--denylist", type=Path, required=True)
    parser.add_argument("--allowlist", type=Path)
    args = parser.parse_args(argv)
    try:
        stage(args)
    except Exception:
        # Tool failures and matched literals may contain private paths or credentials.
        print("Android staging refused. Check inputs, pinned NDK, ELF exports and disclosure policy.", file=sys.stderr)
        return 1
    print("Android jniLibs staged for local review only. Complete SDK disclosure check still required.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
