#!/usr/bin/env python3
"""Prepare and check a local, single-platform binary bundle. Python 3.9+ on POSIX.

Stage the reviewed files in a directory. Write the receipt command's stdout to
a sibling file, then place it at BUNDLE-RECEIPT.json in the directory. Pack to
a different existing directory. Verify or unpack with a separately trusted
archive digest. Unpack creates a new, unwrapped directory for inspection.

Supply approved marker, licence and notices SHA-256 pins independently of the tree.
Before distribution, require the separate disclosure scan of the exact verified
tree, ABI checks and build and licence review. This local tool cannot distribute.
"""

import argparse
from contextlib import contextmanager, ExitStack
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import stat
import struct
import sys
import zipfile


APPLE_SLICES = {"ios-arm64": 2, "ios-arm64-simulator": 7, "tvos-arm64": 3,
                "tvos-arm64-simulator": 8, "macos-arm64": 1}
ANDROID_ABIS = {"arm64-v8a": (2, 183), "armeabi-v7a": (1, 40), "x86_64": (2, 62)}
LICENSE = "ENGINE-BINARY-LICENSE.md"
NOTICES = "ENGINE-THIRD-PARTY-NOTICES.txt"
RECEIPT = "BUNDLE-RECEIPT.json"
FRAMEWORK = "VortxEngine.xcframework"
SERVER = "vortx-streaming-server"
MODULE = b'module VortxEngine {\n    header "vortx_ffi.h"\n    export *\n}\n'
MIB = 1024 * 1024
MAX_ASSET_BYTES = 2 ** 31


class ManifestError(ValueError):
    pass


class BundleParser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid bundle arguments. See --help.\n")


def require(condition, message):
    if not condition:
        raise ManifestError(message)


def pin(value, digits):
    require(isinstance(value, str) and len(value) == digits and re.fullmatch("[0-9a-f]+", value)
            and value != "0" * digits, "invalid or missing identity")
    return value


def bundle_tag(revision, recipe):
    require(type(recipe) is int and recipe == 1, "unsupported recipe")
    return "engine-" + pin(revision, 40)[:12] + "-r1"


def asset_name(platform, revision, recipe):
    require(platform in ("apple", "android"), "unsupported platform")
    return "vortx-engine-" + platform + "-" + bundle_tag(revision, recipe)[7:] + ".zip"


def layout(platform):
    names = [LICENSE, NOTICES, RECEIPT]
    if platform == "android":
        names.extend("jniLibs/" + abi + "/libvortx_ffi.so" for abi in ANDROID_ABIS)
    else:
        require(platform == "apple", "unsupported platform")
        names.extend([SERVER, FRAMEWORK + "/ENGINE-BUNDLE.txt", FRAMEWORK + "/Info.plist"])
        for group in APPLE_SLICES:
            names.extend(FRAMEWORK + "/" + group + "/" + leaf for leaf in
                         ("libvortx_ffi.a", "Headers/vortx/vortx_ffi.h", "Headers/vortx/module.modulemap"))
    return sorted(names)


def check_elf(data, size, abi):
    width, machine = ANDROID_ABIS[abi]
    wide = width == 2
    header, stride = (64, 56) if wide else (52, 32)
    require(data[:7] == b"\x7fELF" + bytes((width, 1, 1)) and
            struct.unpack_from("<HHI", data, 16) == (3, machine, 1), "wrong shared library")
    offset = struct.unpack_from("<Q" if wide else "<I", data, 32 if wide else 28)[0]
    length, entry, count = struct.unpack_from("<HHH", data, 52 if wide else 40)
    require((length, entry) == (header, stride) and 0 < count <= 128 and
            header <= offset <= len(data) - count * stride, "invalid program table")
    executable = dynamic = android = False
    for position in range(offset, offset + count * stride, stride):
        if wide:
            kind, flags, start, _, _, n, _, _ = struct.unpack_from("<II6Q", data, position)
        else:
            kind, start, _, _, n, _, flags, _ = struct.unpack_from("<8I", data, position)
        require(kind != 3 and start + n <= size, "unexpected executable or segment")
        executable |= kind == 1 and flags & 1 != 0 and n > 0
        dynamic |= kind == 2 and n > 0
        if kind == 4:
            end = start + n
            require(end <= len(data), "note outside inspection window")
            while start < end:
                namesz, descsz, tag = struct.unpack_from("<III", data, start)
                name = start + 12
                desc = name + ((namesz + 3) & ~3)
                start = desc + ((descsz + 3) & ~3)
                require(start <= end, "invalid object note")
                if tag == 1 and data[name:name + namesz] == b"Android\0" and descsz >= 4:
                    android = 1 <= struct.unpack_from("<I", data, desc)[0] <= 1000
    require(executable and dynamic and android, "expected an Android shared library")


def check_macho(data, platform, kind):
    magic, cpu, subtype, filetype, count, length = struct.unpack_from("<6I", data)
    require((magic, cpu, subtype & 0xffffff, filetype) == (0xFEEDFACF, 0x0100000C, 0, kind)
            and 0 < count <= 4096 and 32 + length <= len(data), "wrong Apple binary")
    position = 32
    platforms = []
    for _ in range(count):
        command, n = struct.unpack_from("<II", data, position)
        require(command != 0x1D and n >= 8 and n % 8 == 0 and position + n <= 32 + length,
                "signed or malformed Apple binary")
        if command == 0x32:
            require(n >= 24, "invalid build command")
            platforms.append(struct.unpack_from("<I", data, position + 8)[0])
        position += n
    require(position == 32 + length and platforms == [platform], "incorrect Apple platform")


def check_library(data, size, group):
    # A single linked arm64 object, optionally preceded by the BSD archive index.
    require(data.startswith(b"!<arch>\n"), "expected static library")
    pos = 8
    for ordinal in range(2):
        h = data[pos:pos + 60]
        require(h[58:] == b"\x60\n" and h[48:58].strip().isdigit(), "invalid archive member")
        start = pos + 60
        end = start + int(h[48:58])
        name = h[:16].strip()
        if name.startswith(b"#1/"):
            n = int(name[3:])
            require(0 < n <= 256 and start + n < end, "invalid archive name")
            name = data[start:start + n].rstrip(b"\0")
            start += n
        name = name.rstrip(b"/")
        pos = end + (end & 1)
        if ordinal == 0 and name in (b"__.SYMDEF", b"__.SYMDEF SORTED", b"__.SYMDEF_64", b"__.SYMDEF_64 SORTED"):
            continue
        require(pos == size and re.fullmatch(rb"[A-Za-z0-9_-]+\.o", name), "unexpected archive contents")
        check_macho(data[start:end], APPLE_SLICES[group], 1)
        return


def check_plist(data):
    # A compact round trip excludes duplicate keys, ignored tags and hidden metadata.
    # Only plistlib's fixed XML prologue and Apple DTD are valid. No field needs an entity.
    prefix = plistlib.dumps({}).partition(b"<plist ")[0]
    require(len(data) <= limit(FRAMEWORK + "/Info.plist") and data.startswith(prefix + b"<plist "),
            "expected XML framework metadata")
    body = data[len(prefix):]
    require(body.count(b"<") <= 512 and not any(token in body for token in (b"\0", b"<!", b"<?", b"&")),
            "unsafe framework metadata")
    try:
        doc = plistlib.loads(body, fmt=plistlib.FMT_XML)
    except Exception:
        # plistlib exposes different parser and scalar errors for malformed XML.
        raise ManifestError("malformed framework metadata") from None
    require(isinstance(doc, dict) and set(doc) == {"AvailableLibraries", "CFBundlePackageType", "XCFrameworkFormatVersion"}
            and doc["CFBundlePackageType"] == "XFWK" and doc["XCFrameworkFormatVersion"] == "1.0"
            and isinstance(doc["AvailableLibraries"], list), "invalid framework metadata")
    missing = set(APPLE_SLICES)
    for lib in doc["AvailableLibraries"]:
        require(isinstance(lib, dict) and isinstance(lib.get("LibraryIdentifier"), str)
                and lib["LibraryIdentifier"] in missing, "unknown or duplicate slice")
        group = lib["LibraryIdentifier"]
        missing.remove(group)
        expected = dict(LibraryIdentifier=group, HeadersPath="Headers", LibraryPath="libvortx_ffi.a",
                        SupportedArchitectures=["arm64"], SupportedPlatform=group.split("-")[0])
        if group.endswith("-simulator"):
            expected["SupportedPlatformVariant"] = "simulator"
        if "BinaryPath" in lib:
            expected["BinaryPath"] = expected["LibraryPath"]
        require(lib == expected, "invalid framework slice")
    require(not missing, "incomplete framework metadata")
    require(data == plistlib.dumps(doc, sort_keys=False), "noncanonical framework metadata")


def check_member(name, data, size, options):
    if name.endswith(".so"):
        check_elf(data, size, name.split("/")[1])
    elif name.endswith(".a"):
        check_library(data, size, name.split("/")[1])
    elif name == SERVER:
        check_macho(data, 1, 2)
    elif name.endswith("/Info.plist"):
        check_plist(data)
    elif name.endswith("/ENGINE-BUNDLE.txt"):
        require(re.fullmatch(rb"[!-~]{1,128}\n", data) and hashlib.sha256(data).hexdigest() == options.marker_sha256,
                "distribution marker mismatch")
    elif name.endswith("/module.modulemap"):
        require(data == MODULE, "unknown module map")
    elif name.endswith("/vortx_ffi.h"):
        require(hashlib.sha256(data).hexdigest() == options.header_sha256, "public header mismatch")
    elif name in (LICENSE, NOTICES):
        require(b"\0" not in data and data.decode("utf-8").strip(), "invalid licence or notices")
        expected = options.license_sha256 if name == LICENSE else options.notices_sha256
        require(hashlib.sha256(data).hexdigest() == expected, "licence or notices mismatch")


def limit(name):
    if name.endswith("/Info.plist"):
        return 64 * 1024
    if name.endswith((".a", ".so")) or name == SERVER:
        return MAX_ASSET_BYTES - 1
    return 16 * MIB if name == NOTICES else MIB


def receipt(options, files):
    doc = dict(schema=1, platform=options.platform, engine_revision=options.revision, recipe=1,
               tag=bundle_tag(options.revision, 1), marker_sha256=options.marker_sha256,
               license_sha256=files[LICENSE], files=files)
    return (json.dumps(doc, sort_keys=True, indent=2) + "\n").encode("ascii")


DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
READ = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW
CREATE = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW


@contextmanager
def directory(path):
    """Open each component independently. In particular, never resolve a supplied link."""
    path = Path(path)
    require(".." not in path.parts, "parent traversal refused")
    with ExitStack() as stack:
        fd = os.open(path.anchor or ".", DIR)
        stack.callback(os.close, fd)
        for part in path.parts[1 if path.anchor else 0:]:
            fd = os.open(part, DIR, dir_fd=fd)
            stack.callback(os.close, fd)
        yield fd


def identity(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


@contextmanager
def regular(parent, name):
    before = os.stat(name, dir_fd=parent, follow_symlinks=False)
    require(stat.S_ISREG(before.st_mode) and before.st_nlink == 1, "expected a regular file without aliases")
    with os.fdopen(os.open(name, READ, dir_fd=parent), "rb") as stream:
        require(identity(os.fstat(stream.fileno())) == identity(before), "input replaced")
        yield stream, before.st_size
        require(identity(os.fstat(stream.fileno())) == identity(before) ==
                identity(os.stat(name, dir_fd=parent, follow_symlinks=False)), "input changed")


def tree_members(folder, names, prefix="", output=None):
    expected = {name[len(prefix):].split("/", 1)[0] for name in names if name.startswith(prefix)}
    if output is not None:
        require(not os.path.samestat(os.fstat(folder), os.fstat(output)), "output inside input")
    require(set(os.listdir(folder)) == expected, "unexpected or missing bundle entry")
    # Sort by the full archive name, including the slash on directories.
    for leaf in sorted(expected, key=lambda s: s if prefix + s in names else s + "/"):
        path = prefix + leaf
        if path in names:
            with regular(folder, leaf) as (stream, size):
                yield path, stream, size
        else:
            sub = os.open(leaf, DIR, dir_fd=folder)
            try:
                yield from tree_members(sub, names, path + "/", output)
            finally:
                os.close(sub)
    require(set(os.listdir(folder)) == expected, "bundle changed")


def mode(name):
    return 0o755 if name == SERVER else 0o644


def zip_entry(platform, name, size):
    info = zipfile.ZipInfo("vortx-engine-" + platform + "/" + name, (1980, 1, 1, 0, 0, 0))
    info.create_system = 3
    info.external_attr = (stat.S_IFREG | mode(name)) << 16
    info.file_size = size
    info.compress_type = zipfile.ZIP_STORED
    return info


def inspect(options, rows, writer=None):
    files = {}
    supplied = None
    total = 0
    for name, stream, size in rows:
        total += size
        require(0 < size <= limit(name) and total < MAX_ASSET_BYTES, "invalid file size")
        data = stream.read(min(size, 16 * MIB if name == NOTICES else MIB))
        check_member(name, data, size, options)
        if name == RECEIPT:
            supplied = data
        with ExitStack() as stack:
            target = stack.enter_context(writer.open(zip_entry(options.platform, name, size), "w")) if writer else None
            checksum = hashlib.sha256()
            remaining = size
            while data:
                remaining -= len(data)
                require(remaining >= 0, "input grew")
                checksum.update(data)
                if target:
                    target.write(data)
                data = stream.read(MIB)
            require(remaining == 0, "incomplete input")
            if name != RECEIPT:
                files[name] = checksum.hexdigest()
    expected = receipt(options, files)
    if options.command != "receipt":
        # Exact canonical bytes also reject duplicate keys, coercions and extra fields.
        require(supplied == expected, "receipt, file digest or source pin mismatch")
    return expected


def sha256(stream):
    stream.seek(0)
    h = hashlib.sha256()
    for block in iter(lambda: stream.read(MIB), b""):
        h.update(block)
    return h.hexdigest()


def checked_zip(source, size, names, platform):
    """Bound the central directory before the standard library reads it."""
    root = "vortx-engine-" + platform + "/"
    length = sum(46 + len(root + name) for name in names)
    require(length + 42 < size < MAX_ASSET_BYTES, "invalid archive size")
    source.seek(-42, os.SEEK_END)
    tail = source.read(42)
    expected = struct.pack("<4s4H2IH", b"PK\x05\x06", 0, 0, len(names), len(names), length, size - length - 22, 0)
    require(tail[20:] == expected and not tail.startswith(b"PK\x06\x07"), "unexpected ZIP directory")
    with zipfile.ZipFile(source, "r") as archive:
        entries = archive.infolist()
        require(len(entries) == len(names), "wrong entry count")
        offset = 0
        for name, entry in zip(names, entries):
            canonical = zip_entry(platform, name, entry.file_size)
            canonical.CRC = entry.CRC
            canonical.compress_size = entry.file_size
            require(0 < entry.file_size <= limit(name) and entry.header_offset == offset and
                    entry.orig_filename == canonical.filename and not entry.extra and not entry.comment and
                    entry.create_system == 3 and entry.create_version == 20 and entry.extract_version == 20 and
                    not (entry.internal_attr or entry.flag_bits or entry.reserved or entry.volume) and
                    entry.date_time == canonical.date_time and entry.external_attr == canonical.external_attr and
                    entry.compress_type == zipfile.ZIP_STORED and entry.compress_size == entry.file_size,
                    "unexpected ZIP member or metadata")
            header = canonical.FileHeader()
            source.seek(offset)
            require(source.read(len(header)) == header, "local ZIP header mismatch")
            offset += len(header) + entry.file_size
        require(offset == size - length - 22, "unexpected ZIP data")
        for name, entry in zip(names, entries):
            with archive.open(entry) as stream:
                yield name, stream, entry.file_size


def pack(options, folder, names):
    asset = asset_name(options.platform, options.revision, 1)
    with directory(options.output) as out:
        # Reject destinations inside the tree before opening any output.
        original = inspect(options, tree_members(folder, names, output=out))
        temporary = ".bundle-" + secrets.token_hex(16)
        with ExitStack() as cleanup:
            fd = os.open(temporary, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=out)
            cleanup.callback(os.unlink, temporary, dir_fd=out)
            with os.fdopen(fd, "w+b") as stream:
                with zipfile.ZipFile(stream, "w", allowZip64=False) as archive:
                    inspect(options, tree_members(folder, names, output=out), archive)
                stream.flush()
                size = os.fstat(fd).st_size
                require(inspect(options, checked_zip(stream, size, names, options.platform)) == original,
                        "input changed during packaging")
                line = sha256(stream) + "  " + asset + "\n"
            # Exclusive publication. An existing archive or sidecar is never replaced.
            os.link(temporary, asset, src_dir_fd=out, dst_dir_fd=out, follow_symlinks=False)
            with ExitStack() as rollback:
                rollback.callback(os.unlink, asset, dir_fd=out)
                checksum = asset + ".sha256"
                fd = os.open(checksum, CREATE, 0o600, dir_fd=out)
                rollback.callback(os.unlink, checksum, dir_fd=out)
                with os.fdopen(fd, "wb") as stream:
                    stream.write(line.encode("ascii"))
                rollback.pop_all()
            return line


def unpack(options, rows, handles, rollback):
    # Create a fresh tree only, never merge. All names come from layout(), not ZIP metadata.
    target = Path(options.output)
    require(target.name not in ("", ".."), "invalid unpack destination")
    parent = handles.enter_context(directory(target.parent))

    def mkdir(folder, name):
        os.mkdir(name, 0o700, dir_fd=folder)
        rollback.callback(os.rmdir, name, dir_fd=folder)
        fd = os.open(name, DIR, dir_fd=folder)
        handles.callback(os.close, fd)
        return fd

    dirs = {(): mkdir(parent, target.name)}
    for name, stream, size in rows:
        parts = tuple(name.split("/"))
        for i in range(1, len(parts)):
            if parts[:i] not in dirs:
                dirs[parts[:i]] = mkdir(dirs[parts[:i - 1]], parts[i - 1])
        folder = dirs[parts[:-1]]
        fd = os.open(parts[-1], CREATE, 0o600, dir_fd=folder)
        rollback.callback(os.unlink, parts[-1], dir_fd=folder)
        with os.fdopen(fd, "wb") as output:
            for block in iter(lambda: stream.read(MIB), b""):
                output.write(block)
            require(output.tell() == size, "short unpack")
            os.fchmod(fd, mode(name))
    return inspect(options, tree_members(dirs[()], layout(options.platform)))


def execute(options):
    require(options.recipe == "1", "unsupported recipe")
    asset = asset_name(options.platform, options.revision, 1)
    pin(options.marker_sha256, 64)
    pin(options.license_sha256, 64)
    pin(options.notices_sha256, 64)
    if options.platform == "apple":
        pin(options.header_sha256, 64)
    else:
        require(options.header_sha256 is None, "unexpected header pin")
    archive = options.command in ("verify", "unpack")
    require((options.output is not None) == (options.command in ("pack", "unpack")), "check --output")
    require((options.sha256 is not None) == archive, "check --sha256")
    names = layout(options.platform)
    if not archive:
        with directory(options.path) as folder:
            if options.command == "pack":
                return pack(options, folder, names)
            if options.command == "receipt":
                names.remove(RECEIPT)
            doc = inspect(options, tree_members(folder, names))
            return doc.decode("ascii") if options.command == "receipt" else ""
    path = Path(options.path)
    require(path.name == asset, "archive name mismatch")
    digest = pin(options.sha256, 64)
    with ExitStack() as handles, ExitStack() as rollback:
        parent = handles.enter_context(directory(path.parent))
        with regular(parent, path.name) as (stream, size):
            require(0 < size < MAX_ASSET_BYTES and sha256(stream) == digest, "archive digest mismatch")
            original = inspect(options, checked_zip(stream, size, names, options.platform))
            if options.command == "unpack":
                restored = unpack(options, checked_zip(stream, size, names, options.platform), handles, rollback)
                require(restored == original and sha256(stream) == digest, "archive changed during unpack")
        rollback.pop_all()
    return ""


def main(argv=None):
    parser = BundleParser(prog="contributor_bundle.py", description=__doc__, allow_abbrev=False)
    parser.add_argument("command", choices=("receipt", "validate", "pack", "verify", "unpack"))
    parser.add_argument("platform", choices=("apple", "android"))
    parser.add_argument("path", help="platform root for receipt, validate and pack, named ZIP for verify and unpack")
    parser.add_argument("--revision", required=True, help="trusted 40-character lowercase source revision")
    parser.add_argument("--recipe", required=True, help="1")
    parser.add_argument("--marker-sha256", required=True, help="approved distribution marker digest including final LF")
    parser.add_argument("--license-sha256", required=True, help="approved binary licence document digest")
    parser.add_argument("--notices-sha256", required=True, help="approved third-party notices digest")
    parser.add_argument("--header-sha256", help="required reviewed public header digest for Apple")
    parser.add_argument("--sha256", help="independent archive digest for verify and unpack")
    parser.add_argument("--output", help="existing external directory for pack, absent directory for unpack")
    options = parser.parse_args(argv)
    try:
        sys.stdout.write(execute(options))
        return 0
    except ManifestError as error:
        print("Bundle rejected.", error, file=sys.stderr)
    except (OSError, ValueError, TypeError, OverflowError, RuntimeError, IndexError,
            struct.error, zipfile.BadZipFile, zipfile.LargeZipFile):
        print("Bundle rejected. Check the files, layout and destination.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
