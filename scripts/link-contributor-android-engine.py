#!/usr/bin/env python3
"""Locally relink a completed Android recipe 1 build with only the contributor JNI surface.

Use python3 -I -B and absolute paths. --work is the original Gradle recipe-1-UUID directory.
--output is a fresh recipe-1-UUID sibling. Its cargo-jni still requires the normal Android
staging script, private policy and separate full SDK disclosure check before distribution.
"""
import argparse
import hashlib
import importlib.util
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
import tempfile


SCRIPTS = Path(__file__).resolve().parent
# Cargo target directory, NDK clang target and sysroot directory, respectively.
TARGETS = {
    "arm64-v8a": ("aarch64-linux-android",) * 3,
    "armeabi-v7a": ("armv7-linux-androideabi", "armv7a-linux-androideabi", "arm-linux-androideabi"),
    "x86_64": ("x86_64-linux-android",) * 3,
}
RECIPE = re.compile(r"recipe-1-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
PAGE = 16384


def load(script):
    spec = importlib.util.spec_from_file_location(script.stem, SCRIPTS / script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


stage = load(Path("stage-contributor-android-engine.py"))


def archive_identity(path, gate):
    # Cargo can hardlink the top-level staticlib to its own deps directory.
    gate.check(path.resolve(strict=True) == path)
    before = path.lstat()
    gate.check(stat.S_ISREG(before.st_mode) and before.st_uid == os.getuid()
               and 8 < before.st_size <= 1024 * gate.MIB)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        gate.check(os.path.samestat(before, os.fstat(stream.fileno())))
        magic = stream.read(8)
        gate.check(magic == b"!<arch>\n")  # No thin archives referring to external files.
        digest = hashlib.sha256(magic)
        for block in iter(lambda: stream.read(gate.MIB), b""):
            digest.update(block)
        gate.check(stream.tell() == before.st_size and os.fstat(stream.fileno()).st_ctime_ns == before.st_ctime_ns)
    return before.st_dev, before.st_ino, before.st_ctime_ns, digest.hexdigest()


def elf_file(path, abi, gate):
    gate.check(path.resolve(strict=True) == path)
    data = gate.inspect_file(path, 384 * gate.MIB)
    bits, machine = gate.ABIS[abi]
    gate.check(data[:7] == b"\x7fELF" + bytes((bits, 1, 1)) and struct.unpack_from("<HHI", data, 16) == (3, machine, 1))
    return data


def run(scratch, *command):
    return subprocess.run([str(word) for word in command],
                          env={"LC_ALL": "C", "PATH": os.defpath, "TMPDIR": str(scratch)},
                          cwd=scratch, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, check=True, timeout=180).stdout.decode("ascii")


def dependencies(report, gate):
    names = re.findall(r"\(NEEDED\)\s+Shared library: \[(lib[A-Za-z0-9_+]+\.so)\]", report)
    gate.check(0 < len(set(names)) == len(names) == report.count("(NEEDED)") <= 32)
    gate.check(not re.search(r"\((?:RUNPATH|RPATH|TEXTREL)\)|\bTEXTREL\b", report))
    return names


def verify_report(report, names, jni, abi, file_size, gate):
    gate.check(set(dependencies(report, gate)) == set(names))
    gate.check(re.findall(r"\(SONAME\)\s+Library soname: \[([^\]]+)\]", report) == [stage.LIBRARY])
    gate.check(re.search(r"\(FLAGS(?:_1)?\)[^\n]*\b(?:BIND_NOW|NOW)\b", report))
    rows = [line.split() for line in report.splitlines() if line.strip()]
    loads = [row for row in rows if row[0] == "LOAD"]
    stacks = [row for row in rows if row[0] == "GNU_STACK"]
    relro = [row for row in rows if row[0] == "GNU_RELRO"]
    gate.check(loads and len(stacks) == len(relro) == 1 and "".join(stacks[0][6:-1]) == "RW")
    executable = []
    address_limit = 1 << (32 if gate.ABIS[abi][0] == 1 else 64)
    for row in loads:
        alignment = int(row[-1], 16)
        offset, start, size, memory = (int(row[i], 16) for i in (1, 2, 4, 5))
        flags = "".join(row[6:-1])
        gate.check(alignment >= PAGE and alignment & (alignment - 1) == 0 and
                   (start - offset) % alignment == 0 and flags in ("R", "RW", "RE") and
                   0 <= size <= memory and 0 <= start <= address_limit - memory and
                   0 <= offset <= file_size - size)
        if flags == "RE" and size:
            executable.append((start, start + size))
    gate.check(executable)
    gate.check(int(relro[0][5], 16) > 0 and
               (int(relro[0][2], 16) + int(relro[0][5], 16)) % PAGE == 0)
    counts = re.findall(r"Symbol table '\.dynsym' contains (\d+) entries:", report)
    symbols = [row for row in rows if re.fullmatch(r"[0-9]+:", row[0])]
    gate.check(counts == [str(len(symbols))])
    exports = []
    for index, row in enumerate(symbols):
        gate.check(row[0] == f"{index}:" and len(row) >= 7)
        if row[6] == "UND":
            gate.check(index == 0 or (len(row) >= 8 and not row[7].startswith(("Java_", "vortx_"))))
            continue
        gate.check(len(row) == 8 and row[3:6] == ["FUNC", "GLOBAL", "DEFAULT"] and
                   row[6].isdigit() and int(row[6]) > 0)
        address, size = int(row[1], 16), int(row[2], 0)
        if abi == "armeabi-v7a":
            address &= ~1  # ARM32 marks Thumb call targets with bit zero.
        # A zero ELF symbol size means unknown length. Its entry byte must still be in the file.
        gate.check(size >= 0 and any(start <= address and address + max(1, size) <= end
                                     for start, end in executable))
        exports.append(row[7])
    gate.check(sorted(exports) == jni)


def relink(args):
    gate = stage.disclosure()
    gate.check(TARGETS.keys() == gate.ABIS.keys() and len(gate.JNI) == 25)
    jni = sorted(name.decode("ascii") for name in gate.JNI)
    gate.check(all(re.fullmatch(r"Java_com_vortx_android_engine_Vortx(Core|Server)_native[A-Za-z0-9]+", name)
                   for name in jni))
    for path in (args.work, args.output):
        gate.check(path.parent == stage.BUILDS and RECIPE.fullmatch(path.name))
    gate.check(args.work.resolve(strict=True) == args.work and args.work.stat().st_uid == os.getuid()
               and not os.path.lexists(args.output))
    source = args.work / "cargo-jni"
    gate.check(source.resolve(strict=True) == source)
    files = {f"{abi}/{stage.LIBRARY}" for abi in TARGETS}
    before = gate.inventory(source, files)
    archives = {abi: args.work / "target" / target[0] / "release/libvortx_ffi.a"
                for abi, target in TARGETS.items()}
    identities = {abi: archive_identity(path, gate) for abi, path in archives.items()}
    strip = stage.strip_tool(args.ndk, gate)
    tools = strip.parent
    for name in ("clang", "ld.lld", "llvm-readelf"):
        tool = tools / name
        gate.check(tool.resolve(strict=True).parent == tools and tool.is_file() and os.access(tool, os.X_OK))
    reader = tools / "llvm-readelf"
    receipts = []
    with tempfile.TemporaryDirectory(dir=stage.BUILDS, prefix=".link-") as directory:
        scratch = Path(directory)
        script = scratch / "jni.map"
        script.write_text("{\n  global:\n" + "".join(f"    {name};\n" for name in jni) + "  local: *;\n};\n")
        candidate = scratch / "cargo-jni"
        for abi, (_, target, sysroot) in TARGETS.items():
            original = source / abi / stage.LIBRARY
            original_hash = gate.digest(elf_file(original, abi, gate))
            needed = dependencies(run(scratch, reader, "--wide", "--dynamic", original), gate)
            # Only the original dynamic dependencies from the pinned target's API 26 stubs.
            stubs = [tools.parent / "sysroot/usr/lib" / sysroot / "26" / name for name in needed]
            for stub in stubs:
                elf_file(stub, abi, gate)
            raw = candidate / abi / stage.LIBRARY
            raw.parent.mkdir(parents=True)
            preview = scratch / f"{abi}.so"
            run(scratch, tools / "clang", "--no-default-config", f"--target={target}26",
                f"--ld-path={tools / 'ld.lld'}", "-shared", "-Wl,-soname," + stage.LIBRARY,
                "-Wl,--gc-sections,--fatal-warnings,--no-undefined,--no-undefined-version,--build-id=sha1",
                "-Wl,-z,defs,-z,relro,-z,now,-z,text,-z,noexecstack,-z,max-page-size=16384,-z,common-page-size=16384",
                "-Xlinker", f"--version-script={script}", *(f"-Wl,--undefined={name}" for name in jni),
                archives[abi], "-Wl,--no-as-needed", *stubs, "-Wl,--as-needed", "-o", raw)
            raw_hash = gate.digest(elf_file(raw, abi, gate))
            run(scratch, strip, "--strip-all", "--remove-section=.comment", "-o", preview, raw)
            stripped = elf_file(preview, abi, gate)
            gate.check(gate.elf(stripped, abi, {"android_exports": set()}) == len(jni))
            for path in (raw, preview):
                report = run(scratch, reader, "--wide", "--dynamic", "--program-headers", "--dyn-syms", path)
                verify_report(report, needed, jni, abi, path.stat().st_size, gate)
            receipts.append((abi, identities[abi][-1], original_hash, raw_hash, gate.digest(stripped)))
        gate.check(before == gate.inventory(source, files))
        gate.inventory(candidate, files)
        for abi, _, _, raw_hash, _ in receipts:
            gate.check(identities[abi] == archive_identity(archives[abi], gate))
            gate.check(raw_hash == gate.digest(elf_file(candidate / abi / stage.LIBRARY, abi, gate)))
        args.output.mkdir(mode=0o700)
        candidate.rename(args.output / "cargo-jni")
    return receipts


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--ndk", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        receipts = relink(args)
    except Exception:
        print("Android relink refused. Check recipe inputs, pinned NDK, dependencies, JNI and ELF layout.", file=sys.stderr)
        return 1
    print("SHA256  ABI  archive  original  relinked  stripped-preview")
    for row in receipts:
        print(*row)
    print("Private relink complete. Android staging and full SDK disclosure remain required.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
