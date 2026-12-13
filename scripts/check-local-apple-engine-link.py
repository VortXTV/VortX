#!/usr/bin/env python3
"""Offline Swift import and unsigned link check for an unpacked local Apple kit.

Uses the installed Apple SDKs. Creates no app, runs no linked code and removes
all probes and module caches on exit. This does not check player dependencies,
daemon embedding, app packaging or runtime isolation.
"""
from __future__ import annotations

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
ROOT = SCRIPTS.parent
VERIFIER = SCRIPTS / "verify-local-engine-kit.py"
XCRUN = "/usr/bin/xcrun"


def helper(name):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


APPLE = helper("verify-native-apple-package")
EXPORTS = helper("engine_bundle")
ABI = {
    "ios-tvos": "5e05366059264152013f7ee758bdae2331a112748e56c1a22ee05f7b609042f4",
    "macos": "2356b602929c676cfb57c76b29456a30537f20f29e22239789345b788fc1e0ac",
}
SDKS = {"ios": "iphoneos", "ios-sim": "iphonesimulator", "macos": "macosx",
        "tvos": "appletvos", "tvos-sim": "appletvsimulator"}
IDS = {"ios": "com.stremiox.app.native-dev", "macos": "com.stremiox.mac-dev",
       "tvos": "com.stremiox.tv-dev", "lite": "com.stremiox.tv.lite-dev"}


def require(condition):
    if not condition:
        raise ValueError("Apple link check refused")


def run(work, *command):
    # Never inherit build settings, search paths, credentials or user caches.
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
           "HOME": str(work), "TMPDIR": str(work), "CFFIXED_USER_HOME": str(work)}
    return subprocess.run(command, cwd=work, env=env, timeout=300, check=True,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL).stdout


def verify(args, work):
    result = run(work, sys.executable, "-IB", str(VERIFIER), "--platform", "apple",
                 "--kit", str(args.kit), "--record", str(args.record),
                 "--record-sha256", args.record_sha256, "--revision", args.revision)
    require(result == b"Local engine kit verified.\n")


def public_names():
    sections = EXPORTS.read_exports(ROOT / "engine-bundle/exports.txt")
    for section, pin in ABI.items():
        raw = "".join(name + "\n" for name in sections[section]).encode("ascii")
        require(hashlib.sha256(raw).hexdigest() == pin)
    return sections


def check_exports(work, path, names):
    lines = run(work, XCRUN, "nm", "-m", "-gU", str(path)).splitlines()
    require(not any(b"private external" in line for line in lines))
    found = [line.split()[-1] for line in lines if b" external " in line]
    require(sorted(found) == sorted(("_" + name).encode() for name in names))


def check_map(path, archive, names):
    # Each live reference must resolve in this member set. An archive merely
    # appearing in the object list or the dead-stripped tail is insufficient.
    lines = path.read_bytes().splitlines()
    markers = [b"# Object files:", b"# Sections:", b"# Symbols:"]
    require(all(lines.count(marker) == 1 for marker in markers))
    objects, sections, symbols = (lines.index(marker) for marker in markers)
    require(objects < sections < symbols)
    indices, engine = set(), set()
    for line in lines[objects + 1:sections]:
        row = re.fullmatch(rb"\[\s*(\d+)\]\s+(.+)", line)
        require(row and int(row[1]) not in indices)
        indices.add(int(row[1]))
        if b"libvortx_ffi.a" in row[2]:
            require(re.fullmatch(re.escape(os.fsencode(archive)) + rb"\([^()]+\)", row[2]))
            engine.add(int(row[1]))
    expected = {("_" + name).encode() for name in names}
    found = set()
    for line in lines[symbols + 1:]:
        if line.startswith(b"# Dead Stripped Symbols:"):
            break
        row = re.fullmatch(rb"0x[0-9a-fA-F]+\s+0x[0-9a-fA-F]+\s+\[\s*(\d+)\]\s+(\S+)", line)
        if row and row[2] in expected:
            require(int(row[1]) in engine and row[2] not in found)
            found.add(row[2])
    require(found == expected)


def check_product(path, platform, install_name):
    # Thin arm64 MH_DYLIB, with a fixed development identity, no signature or entry point.
    with path.open("rb") as stream:
        magic, cpu, _, kind, count, size, _, _ = struct.unpack("<8I", stream.read(32))
        require((magic, cpu, kind) == (0xFEEDFACF, 0x0100000C, 6))
        require(0 < count <= size // 8 and size <= 1024 * 1024)
        commands = stream.read(size)
    require(len(commands) == size)
    offset, builds, ids = 0, [], []
    for _ in range(count):
        cmd, length = struct.unpack_from("<II", commands, offset)
        require(length >= 8 and length % 8 == 0 and offset + length <= size)
        require(cmd not in (0x1D, 0x80000028))  # LC_CODE_SIGNATURE, LC_MAIN
        if cmd == 0x32:  # LC_BUILD_VERSION
            require(length >= 24)
            builds.append(struct.unpack_from("<II", commands, offset + 8))
        if cmd == 0xD:  # LC_ID_DYLIB
            start = struct.unpack_from("<I", commands, offset + 8)[0]
            require(24 <= start < length)
            name, end, _ = commands[offset + start:offset + length].partition(b"\0")
            require(end)
            ids.append(name)
        offset += length
    major, minor = map(int, APPLE.FLOORS[platform].split("."))
    require(offset == size and ids == [install_name.encode()])
    require(builds == [(int(APPLE.PLATFORMS[platform]), major << 16 | minor << 8)])


def witness(paths):
    result = []
    for path in paths:
        info = path.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and path.resolve(strict=True) == path)
        result.append((info.st_dev, info.st_ino, info.st_ctime_ns, APPLE.sha256(path)))
    return result


def probe(args, work, platform, lite, sections):
    system, _, simulator = platform.partition("-")
    sdk = SDKS[platform]
    target = "arm64-apple-" + system + APPLE.FLOORS[platform] + ("-simulator" if simulator else "")
    sdk_path = run(work, XCRUN, "--sdk", sdk, "--show-sdk-path").decode().strip()
    require(Path(sdk_path).is_absolute())
    swift = (XCRUN, "--sdk", sdk, "swiftc", "-sdk", sdk_path, "-target", target,
             "-module-cache-path", str(work / "cache"))
    variant = "lite" if lite else system
    archive_names = sections["macos" if system == "macos" else "ios-tvos"]
    # Lite uses the tvOS archive but must import only the base functions.
    names = sections["macos"] if lite else archive_names
    directory = args.kit / "VortxEngine.xcframework" / APPLE.ENGINE_SLICES[platform]
    archive = directory / "libvortx_ffi.a"
    headers = directory / "Headers/vortx"
    files = [archive, headers / "module.modulemap", headers / "vortx_ffi.h"]
    source, obj = work / "Probe.swift", work / "Probe.o"
    source.write_text("import VortxEngine\npublic func reference(_ i: Int) -> Any? {\n switch i {\n"
                      + "".join(f" case {i}: return {name} as Any\n" for i, name in enumerate(names))
                      + " default: return nil\n }\n}\n", encoding="ascii")
    exports = work / "exports.txt"
    exports.write_text("".join("_" + name + "\n" for name in names), encoding="ascii")
    files.extend([source, exports])
    original = witness(files)
    verify(args, work)
    check_exports(work, archive, archive_names)
    run(work, *swift, "-swift-version", "6", "-strict-concurrency=complete", "-warnings-as-errors",
        "-parse-as-library", "-emit-object", "-I", str(headers), str(source), "-o", str(obj))
    imports = run(work, XCRUN, "nm", "-ju", str(obj)).splitlines()
    require(sorted(name for name in imports if name.startswith(b"_vortx_")) ==
            sorted(("_" + name).encode() for name in names))
    product = work / (IDS[variant] + ".dylib")
    identity = "@rpath/" + product.name
    link_map = work / "probe.map"
    link = (*swift, "-emit-library", "-module-name", "LocalEngineProbe", str(obj), str(archive),
            "-framework", "Security", "-framework", "CoreFoundation", "-framework", "SystemConfiguration",
            "-lresolv", "-liconv", "-Xlinker", "-no_adhoc_codesign", "-Xlinker", "-install_name",
            "-Xlinker", identity, "-Xlinker", "-map", "-Xlinker", str(link_map),
            "-Xlinker", "-exported_symbols_list", "-Xlinker", str(exports), "-o", str(product))
    files.append(obj)
    original.extend(witness([obj]))
    require(witness(files) == original)
    verify(args, work)
    run(work, *link)
    verify(args, work)
    require(witness(files) == original)
    check_map(link_map, archive, names)
    check_product(product, platform, identity)
    check_exports(work, product, names)


def check(args):
    root = args.scratch_root
    for path in (root, args.kit, args.record):
        require(path.is_absolute() and path.resolve(strict=True) == path and not path.is_relative_to(ROOT))
    require(root.is_dir() and args.kit.is_dir() and args.record.is_file())
    require(root.stat().st_uid == os.getuid() and stat.S_IMODE(root.stat().st_mode) == 0o700)
    require(not root.is_relative_to(args.kit))
    for pin, width in ((args.record_sha256, 64), (args.revision, 40)):
        require(len(pin) == width and re.fullmatch("[0-9a-f]+", pin) and pin != "0" * width)
    require(not any(os.environ.get(key) for key in (
        "XCODE_XCCONFIG_FILE", "VORTX_EDGE_SECRET", "TRAKT_CLIENT_ID", "SIMKL_CLIENT_ID",
        "CODE_SIGN_IDENTITY", "CODE_SIGN_ENTITLEMENTS", "PROVISIONING_PROFILE", "PROVISIONING_PROFILE_SPECIFIER")))
    sections = public_names()
    with tempfile.TemporaryDirectory(dir=root, prefix="apple-link-") as temp:
        verify(args, Path(temp))
        for platform in SDKS:
            for lite in ((False, True) if platform.startswith("tvos") else (False,)):
                work = Path(temp) / (platform + ("-lite" if lite else ""))
                work.mkdir(mode=0o700)
                probe(args, work, platform, lite, sections)


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid Apple link check arguments. See --help.\n")


def main(argv=None):
    parser = Parser(description=__doc__, allow_abbrev=False)
    for name in ("kit", "record", "scratch-root"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--record-sha256", required=True)
    parser.add_argument("--revision", required=True)
    argv = sys.argv[1:] if argv is None else argv
    args = parser.parse_args(argv)
    if sum(arg.startswith("--") for arg in argv) != 5:
        parser.error("duplicate argument")
    try:
        check(args)
    except (OSError, RuntimeError, ValueError, struct.error, subprocess.SubprocessError):
        print("Offline Apple engine link check failed.", file=sys.stderr)
        return 1
    print("Checked unsigned Swift engine links for five Apple slices and two Lite variants.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
