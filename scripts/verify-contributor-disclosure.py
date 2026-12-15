#!/usr/bin/env python3
"""Read-only disclosure check for a complete, unwrapped, contributor SDK.

Use with the bundle validator and ABI checks. Pass trusted SHA-256 pins for
the license, third-party notices and one-line marker including its LF. Never derive those
pins from the candidate. The mandatory denylist is one UTF-8 literal per line
for restricted names, services, paths and secrets. A denied literal always
fails, including in notices. Optional JSON arrays of exact reviewed values are
hosts, member_names, android_exports, daemon_exports and relative_sha256.
Reviewed hosts apply only to the pinned license and notices, never to code.
Only the invitation kit can opt into binary_references_sha256. Its complete
private inventory must match the independently reviewed commitment below.
Keep both policy files owner-only outside the repository and SDK. No globs or
regular expressions. Only a new receipt may be written. No matched text is logged.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import struct
import sys


SLICES = {"ios-arm64": 2, "ios-arm64-simulator": 7, "tvos-arm64": 3,
          "tvos-arm64-simulator": 8, "macos-arm64": 1}
ABIS = {"arm64-v8a": (2, 183), "armeabi-v7a": (1, 40), "x86_64": (2, 62)}
XC = "VortxEngine.xcframework"
DAEMON = "vortx-streaming-server"
NOTICE = "ENGINE-THIRD-PARTY-NOTICES.txt"
LICENSE = "ENGINE-BINARY-LICENSE.md"
MANIFEST = "BUNDLE-RECEIPT.json"
BASE = {b"_vortx_" + key for key in b"""
init_runtime init_from_state_json dispatch_json resolve_json get_state_json get_state_delta_json
string_free engine_free resource_host_abi_version resource_host_new resource_host_load_json
resource_host_free cancel_new cancel_cancel cancel_free owner_history_canonicalize_evidence_json
owner_history_session_open owner_history_session_fork owner_history_session_json owner_history_session_free
""".split()}
SERVER = {b"_vortx_server_" + name for name in b"start port base_url stop".split()}
JNI = {b"Java_com_vortx_android_engine_VortxCore_native" + method for method in b"""
InitRuntime InitFromStateJson DispatchJson ResolveJson GetStateJson GetStateDeltaJson EngineFree
ResourceHostAbiVersion ResourceHostNew ResourceHostLoadJson ResourceHostFree CancelNew CancelCancel
CancelFree OwnerHistoryCanonicalize OwnerHistoryOpen OwnerHistoryFork OwnerHistoryRequest OwnerHistoryClose
""".split()}
JNI |= {b"Java_com_vortx_android_engine_VortxServer_native" + name
        for name in b"Start Port BaseUrl Stop ProtectedV1 RecoverV1".split()}
REPO = Path(__file__).resolve().parents[1]
MIB = 1024 * 1024

# Commit to the full independently checked private inventory without publishing
# the binaries or their contents. Every new build needs a fresh review.
BINARY_REFERENCE_SET = "c0571314c7c20e767c084fe6d61fa9faad5f1a1d2af9c7dd6f1400478aa058df"


class Rejected(Exception):
    """Reasons are constants, never file names, matching bytes, parser errors or tool output."""


def check(condition, reason="structure"):
    if not condition:
        raise Rejected(reason)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def inspect_file(path, cap, private=False):
    before = path.lstat()
    check(stat.S_ISREG(before.st_mode) and before.st_nlink == 1 and 0 < before.st_size <= cap, "file")
    if private:
        check(before.st_uid == os.getuid() and before.st_mode & 0o077 == 0, "policy-permissions")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        check(os.path.samestat(before, os.fstat(stream.fileno())), "changed")
        data = stream.read(before.st_size + 1)
        after = os.fstat(stream.fileno())
    check(len(data) == before.st_size and before.st_ctime_ns == after.st_ctime_ns, "changed")
    return data


def no_duplicate_keys(pairs):
    result = dict(pairs)
    check(len(result) == len(pairs), "duplicate-key")
    return result


def policy(path, root):
    target = path.resolve(strict=True)
    check(not target.is_relative_to(REPO) and not target.is_relative_to(root), "policy-location")
    return inspect_file(path, MIB, True).decode("utf-8")


def policies(args, root):
    forbidden = [word.strip().encode() for word in policy(args.denylist, root).splitlines() if word.strip()]
    check(0 < len(forbidden) <= 2048 and all(2 <= len(w) <= 2048 and b"\0" not in w for w in forbidden), "policy")
    allowed = {key: set() for key in ("hosts", "member_names", "android_exports", "daemon_exports",
                                      "relative_sha256", "binary_references_sha256")}
    if args.allowlist:
        data = json.loads(policy(args.allowlist, root), object_pairs_hook=no_duplicate_keys)
        check(type(data) is dict and data.keys() <= allowed.keys(), "policy")
        for key, values in data.items():
            check(type(values) is list and len(values) <= 8192, "policy")
            # Pinned credits may end a parenthesised link with no slash.
            # Require the exact authority including punctuation, never a prefix.
            pattern = r"[\w.$-]{1,254}\)" if key == "hosts" else None
            for item in values:
                check(type(item) is str and (re.fullmatch(r"[\w.$-]{1,255}", item, re.ASCII) or
                      (pattern and re.fullmatch(pattern, item, re.ASCII))), "policy")
                allowed[key].add(item.encode("ascii"))
            if key == "binary_references_sha256":
                refs = allowed[key]
                check(refs and len(refs) == len(values) and all(re.fullmatch(rb"[a-f0-9]{64}", x) for x in refs)
                      and digest(b"\n".join(sorted(refs)) + b"\n") == BINARY_REFERENCE_SET, "binary-policy")
    return {value.lower() for value in forbidden}, allowed


# Search the actual bytes, including non-loading sections, padding and archive indexes.
# The owner supplies additional literals privately, including any private infrastructure.
HAZARDS = {
    "host-path": rb"(?:[/\\](?:users|home|root|private[/\\](?:var|tmp)|tmp|builds|workspace|volumes)[/\\]|\b[a-z]:[/\\][a-z._0-9 -]{2,80}[/\\]|\.cargo[/\\]registry|\.rustup[/\\]|[/\\]runner[/\\]_work[/\\]|[/\\]var[/\\](?:tmp|folders)[/\\]|[/\\]opt[/\\](?:build|runner)[/\\])",
    "credential": rb"(?:-----begin [a-z0-9 ]{0,48}private key-----|(?:bearer|basic) [a-z0-9._~+/-]{20,}|(?:token|secret|password|api[_-]?key|access[_-]?key|signature)[\"' \t]{0,5}[:=][\"' \t]{0,5}[a-z0-9._~+/-]{12,}|(?:gh[pousr]_|github_pat_)[a-z0-9_]{20,}|(?:akia|asia)[a-z0-9]{16}\b)",
    "internal": rb"(?:\.unstripped|\.dsym[/\\]|\.git[/\\](?:objects|config)|\.env\.(?:local|production)|[/\\]target[/\\](?:release|debug)[/\\])",
    "object-metadata": rb"(?:\.rs\.rcgu\.o\b|\.rcgu\.o\b|\.dwarf(?:[/\\]|\x00)|\.rmeta\b|\.rlib\b|rust_begin_unwind|\.pdb\x00)",
    "private-host": rb"\b[a-z0-9_-]{1,63}\.(?:internal|private|lan|local)(?:[/:\x00\s]|$)",
}
SCANS = [(label, re.compile(pattern)) for label, pattern in HAZARDS.items()]
URL = re.compile(rb"(?:https?|wss?|ftps?|ssh|s3|postgres(?:ql)?|rediss?)://([^/\s?#\x00- \x7f-\xff\"'<>]{1,512})")
SOURCE = re.compile(rb"(?:crates|src|library|registry/src)/[a-zA-Z0-9_.+/-]{1,512}\.(?:rs|cpp|cc|swift|kt|c)\b")
DEBUG = re.compile(rb"(?:^|[._])(?:debug|zdebug|stab|gdb|llvm|dwarf|gnu_debug|gnu\.lto|rustc|swift_ast)")


def scan(data, forbidden, allowed, *, plist=False, pinned_attribution=False, binary_hash=None, view="raw"):
    def reviewed(kind, match):
        if not binary_hash:
            return False
        start, end = match.span()
        record = f"v1 {binary_hash} {view} {kind} {start} {end - start} {digest(data[start:end])}"
        return digest(record.encode("ascii")).encode("ascii") in allowed["binary_references_sha256"]

    folded = data.lower()
    for value in forbidden:
        check(value not in folded, "literal")
    for reason, pattern in SCANS:
        for match in pattern.finditer(folded):
            # Only the independently identified binary coincidences can pass.
            # Literal denials, internal files and object metadata have no exception.
            check(reason in ("credential", "private-host", "host-path") and reviewed(reason, match), reason)
    # Skip only the exact standard XML prologue in Info.plist for the URI check.
    # All bytes, including that prologue, still passed the literal and hazard checks.
    start = 0
    if plist:
        prefix = plistlib.dumps({}, fmt=plistlib.FMT_XML).partition(b"<plist ")[0]
        if data.startswith(prefix):
            start = len(prefix)
    for match in URL.finditer(folded, start):
        address = match[1]
        check(b"@" not in address and len(address) < 512, "endpoint")
        host, sep, port = address.partition(b":")
        check((pinned_attribution and host in allowed["hosts"] and
               (not sep or (not host.endswith(b")") and port.isdigit())))
              or reviewed("URL", match), "endpoint")
    found = set()
    for match in SOURCE.finditer(data):
        sha = digest(match[0])
        check(sha.encode() in allowed["relative_sha256"] and
              (not binary_hash or reviewed("SOURCE", match)), "source-name")
        found.add(sha)
    return found


def scan_bytes(data, forbidden, allowed, *, plist=False, pinned_attribution=False, binary=False):
    binary_hash = digest(data) if binary and allowed.get("binary_references_sha256") else None
    findings = scan(data, forbidden, allowed, plist=plist, pinned_attribution=pinned_attribution,
                    binary_hash=binary_hash)
    # UTF-16LE/BE and adjacent zero-separated pieces in binary strings.
    if b"\x00" in data:
        findings.update(scan(data.replace(b"\0", b""), forbidden, allowed,
                             binary_hash=binary_hash, view="nul_removed"))
    return findings


def sized(data, start, length):
    check(0 <= start <= len(data) and 0 <= length <= len(data) - start)
    return data[start:start + length]


def string_at(table, offset):
    check(0 <= offset < len(table))
    end = table.find(b"\0", offset, offset + 4097)
    check(end >= 0, "symbol-table")
    return table[offset:end]


def verify_symbol(name):
    check(re.fullmatch(rb"[\x21-\x7e]+", name) and
          not name.startswith((b"_ZN", b"__ZN", b"_R", b"__R")), "private-symbol")


def export_names(trie):
    """The dynamic loader may expose additional names outside LC_SYMTAB."""
    def integer(at):
        value = 0
        for shift in range(0, 64, 7):
            byte = trie[at]
            at += 1
            value |= (byte & 127) << shift
            if byte < 128:
                return value, at
        raise Rejected("export-trie")

    pending, visited, found = [(0, b"")], set(), set()
    while pending:
        start, prefix = pending.pop()
        check(start not in visited and len(visited) < 4096 and len(prefix) <= 512, "export-trie")
        visited.add(start)
        length, cursor = integer(start)
        if length:
            # Ordinary address exports only. Re-exports carry another name.
            flags, value = integer(cursor)
            _, end = integer(value)
            check(flags == 0 and end == cursor + length and prefix and prefix not in found, "export-trie")
            found.add(prefix)
            cursor = end
        children = trie[cursor]
        cursor += 1
        for _ in range(children):
            suffix = string_at(trie, cursor)
            check(suffix and len(pending) < 4096, "export-trie")
            target, cursor = integer(cursor + len(suffix) + 1)
            pending.append((target, prefix + suffix))
    return found


def macho(blob, platform, executable=False):
    """Inspect a thin arm64 input. Never infer a clean symbol table from an empty utility result."""
    magic, cpu, _, kind, count, length, _, _ = struct.unpack_from("<8I", blob)
    check((magic, cpu, kind) == (0xfeedfacf, 0x100000c, 2 if executable else 1), "mach-format")
    check(1 <= count <= 8192 and 32 + length <= len(blob))
    cursor, table, version, sections, trie = 32, None, None, [], None
    unwind_end = 0
    for _ in range(count):
        command, size = struct.unpack_from("<II", blob, cursor)
        check(size >= 8 and size % 8 == 0 and cursor + size <= 32 + length)
        if command == 0x32:  # LC_BUILD_VERSION
            check(size >= 24 and version is None)
            target, version = struct.unpack_from("<II", blob, cursor + 8)
            check(target == platform and (not executable or version == 14 << 16), "deployment")
        elif command == 0x19:  # LC_SEGMENT_64
            check(size >= 72)
            nsects, = struct.unpack_from("<I", blob, cursor + 64)
            check(size == 72 + nsects * 80 and len(sections) + nsects <= 255)
            names = [blob[cursor + 8:cursor + 24]]
            for i in range(nsects):
                at = cursor + 72 + i * 80
                label, group = blob[at:at+16], blob[at+16:at+32]
                names.extend([label, group])
                address, length_bytes, start, alignment = struct.unpack_from("<QQII", blob, at + 32)
                flags, = struct.unpack_from("<I", blob, at + 64)
                sections.append((label, group, address, length_bytes, start, flags))
                # Darwin's relocatable linker marks compact unwind records S_ATTR_DEBUG.
                # Accept only the exact section and bounded array of arm64 records.
                if flags & 0x02000000 or label == b"__compact_unwind":
                    check(not executable and not unwind_end and flags == 0x02000000 and
                          label == b"__compact_unwind" and group == b"__LD".ljust(16, b"\0") and
                          alignment == 3 and start % 8 == 0 and length_bytes and length_bytes % 32 == 0 and
                          32 + length <= start and start + length_bytes <= len(blob), "debug-section")
                    unwind_end = start + length_bytes
            check(all(not DEBUG.search(n.lower()) for n in names), "debug-section")
        elif command in (0x80000033, 0x80000022, 0x22):
            check(size == (16 if command == 0x80000033 else 48))
            start, size_bytes = struct.unpack_from("<II", blob, cursor + size - 8)
            if size_bytes:
                check(executable and trie is None and size_bytes <= MIB, "export-trie")
                trie = export_names(sized(blob, start, size_bytes))
        elif command == 2:  # LC_SYMTAB
            check(size == 24 and table is None)
            table = struct.unpack_from("<4I", blob, cursor + 8)
        cursor += size
    check(cursor == 32 + length and table and version and sections, "mach-metadata")
    symbols, count, start, length = table
    check(0 < count <= 1_000_000 and symbols >= max(cursor, unwind_end) and start >= symbols + count * 16)
    check(length <= 32 * MIB and length > 0)
    names = sized(blob, start, length)
    exposed = set()
    known_names = set()
    for index in range(count):
        offset, flags, section, descriptor, value = struct.unpack_from("<IBBHQ", blob, symbols + index * 16)
        name = string_at(names, offset)
        known_names.add(name)
        check(not flags & 0xe0, "debug-stab")
        if not flags & 1:
            check(not executable and 0 < section <= len(sections), "named-local")
            label, group, address, extent, data_start, attributes = sections[section - 1]
            check(address <= value < address + extent <= 1 << 64, "named-local")
            # Darwin's anonymized labels encode their one-based position in the nlist.
            ordinal = f"{index + 1:03}".encode()
            if name == b"l" + ordinal:
                check((flags, descriptor) in {(0x0e, 0), (0x0e, 0x20), (0x1e, 0), (0x1e, 0xa0)} and
                      attributes & 0xff != 2 and label.rstrip(b"\0") not in (b"__cstring", b"__compact_unwind") and
                      ((attributes in (1, 0x12) and data_start == 0) or
                       (cursor <= data_start and data_start + extent <= symbols)),
                      "named-local")
            elif name == b"LC" + ordinal:
                check((flags, descriptor) == (0x1e, 0) and attributes == 2 and
                      group == b"__TEXT".ljust(16, b"\0") and label == b"__cstring".ljust(16, b"\0") and
                      cursor <= data_start and data_start + extent <= symbols and
                      blob[data_start + extent - 1] == 0 and
                      (value == address or blob[data_start + value - address - 1] == 0), "named-local")
            else:
                check(flags == 0x0e and descriptor == 0 and
                      (not name or re.fullmatch(rb"[Ll](?:tmp|BB|BE)[0-9_]+", name)), "named-local")
            continue
        verify_symbol(name)
        check(not flags & 0x10, "private-external")
        if flags & 0x0e == 0:
            check(section == 0 and value == 0 and not name.startswith(b"_vortx_"), "undefined")
            continue
        check(flags & 0x0e == 0x0e and 0 < section <= len(sections) and name not in exposed, "external")
        exposed.add(name)
    check(trie is None or trie <= exposed, "export-trie")
    # Unreferenced private strings in a partially stripped nlist are still distributed.
    check(all(m[0] in known_names or m[0] == b" " for m in re.finditer(rb"[^\0]+", names)), "unused-symbol")
    return exposed


def archive(data, platform, allowed):
    """Darwin ranlib archives, including the extended BSD member name convention."""
    check(data.startswith(b"!<arch>\n"), "archive")
    expected = BASE if platform == 1 else BASE | SERVER
    cursor, index, members, names = 8, None, {}, set()
    while cursor < len(data):
        start = cursor
        header = sized(data, cursor, 60)
        check(header[58:] == b"\x60\n" and header[48:58].strip().isdigit(), "member")
        size = int(header[48:58])
        cursor += 60
        payload = sized(data, cursor, size)
        cursor += size
        if cursor % 2:
            check(sized(data, cursor, 1) == b"\n")
            cursor += 1
        name = header[:16].rstrip()
        if name.startswith(b"#1/"):
            check(name[3:].isdigit() and 0 < int(name[3:]) <= 512, "member")
            length = int(name[3:])
            name = sized(payload, 0, length).rstrip(b"\0")
            payload = payload[length:]
        else:
            name = name.removesuffix(b"/")
        if name in (b"__.SYMDEF", b"__.SYMDEF SORTED"):
            check(index is None and start == 8, "index")
            index = payload
            continue
        check(name in {b"vortx_ffi_localized.o"} | allowed["member_names"] and len(members) < 128, "member-name")
        exports = macho(payload, platform)
        check(exports and not names.intersection(exports), "member-symbol")
        members[start] = exports
        names.update(exports)
    check(index and members and names == expected, "exports")
    entry_size, = struct.unpack_from("<I", index)
    check(entry_size == len(names) * 8)
    length, = struct.unpack_from("<I", index, 4 + entry_size)
    check(length <= 1024 * 1024)
    strings = sized(index, 8 + entry_size, length)
    check(not index[8 + entry_size + length:].strip(b"\0\n"), "index")
    seen = set()
    for symbol, offset in struct.iter_unpack("<II", index[4:4 + entry_size]):
        name = string_at(strings, symbol)
        check(name not in seen and name in members.get(offset, ()), "index")
        seen.add(name)
    check(seen == expected and set(strings.split(b"\0")) <= expected | {b""}, "index")
    return len(names)


def elf(data, abi, allowed):
    """Inspect section names and every entry of the dynamic symbol table, including non-exports."""
    check(data[:4] == b"\x7fELF" and data[5:7] == b"\1\1", "elf-format")
    wide = data[4] == 2
    header = struct.unpack_from("<HHIQQQIHHHHHH" if wide else "<HHIIIIIHHHHHH", data, 16)
    kind, machine, version, _, _, offset, _, ehsize, _, _, stride, count, string_index = header
    check((data[4], machine) == ABIS[abi] and kind == 3 and version == 1, "abi")
    check(ehsize == (64 if wide else 52) and stride == (64 if wide else 40) and
          1 < count <= 16384 and 0 < string_index < count and offset >= ehsize)
    layout = "<IIQQQQIIQQ" if wide else "<10I"
    sections = [struct.unpack_from(layout, data, offset + i * stride) for i in range(count)]
    names = sections[string_index]
    check(names[1] == 3 and sections[0][1] == 0)
    strings = sized(data, names[4], names[5])
    symbols, string_tables = None, {}
    for i, section in enumerate(sections):
        name = string_at(strings, section[0])
        kind, flags, start, size = section[1], section[2], section[4], section[5]
        if kind != 8:
            check(start + size <= len(data))
        if not i:
            continue
        check(name and not DEBUG.search(name.lower()) and not flags & 0x800 and
              kind != 2 and name not in (b".symtab", b".strtab", b".comment"), "debug-section")
        if kind == 11 or name == b".dynsym":
            check(kind == 11 and name == b".dynsym" and symbols is None, "symbol-table")
            symbols = section
        if kind == 3:
            check(name in (b".dynstr", b".shstrtab") and name not in string_tables)
            string_tables[name] = i
    check(symbols and symbols[6] == string_tables.get(b".dynstr") and
          string_index == string_tables.get(b".shstrtab"), "symbol-table")
    strings_section = sections[symbols[6]]
    strings = sized(data, strings_section[4], strings_section[5])
    stride = 24 if wide else 16
    check(symbols[9] == stride and symbols[5] % stride == 0 and 1 < symbols[5] // stride <= 1_000_000)
    exposed = set()
    for i in range(symbols[5] // stride):
        at = symbols[4] + i * stride
        if i == 0:
            check(sized(data, at, stride) == bytes(stride))
            continue
        if wide:
            index, info, other, section, _, _ = struct.unpack_from("<IBBHQQ", data, at)
        else:
            index, _, _, info, other, section = struct.unpack_from("<IIIBBH", data, at)
        name = string_at(strings, index)
        verify_symbol(name)
        check(info >> 4 in (1, 2) and info & 15 != 4, "named-local")
        if section == 0:
            check(not name.startswith((b"Java_", b"vortx_")), "undefined")
            continue
        check(0 < section < count and other & 3 in (0, 3) and info & 15 == 2 and
              name not in exposed, "external")
        exposed.add(name)
    reviewed = JNI | {key[1:] for key in BASE | SERVER} | allowed["android_exports"]
    check(JNI <= exposed <= reviewed, "exports")
    return len(exposed)


def expected(platform):
    files = {LICENSE, NOTICE, MANIFEST}
    if platform == "apple":
        files.update((DAEMON, XC + "/Info.plist", XC + "/ENGINE-BUNDLE.txt"))
        for name in SLICES:
            files.update(f"{XC}/{name}/{file}" for file in
                         ("libvortx_ffi.a", "Headers/vortx/vortx_ffi.h", "Headers/vortx/module.modulemap"))
    else:
        files.update(f"jniLibs/{name}/libvortx_ffi.so" for name in ABIS)
    return files


def inventory(root, files):
    dirs = {str(parent) for file in files for parent in Path(file).parents}
    result = {}

    def visit(directory):
        with os.scandir(directory) as entries:
            for entry in entries:
                path = Path(entry.path)
                key = path.relative_to(root).as_posix()
                meta = entry.stat(follow_symlinks=False)
                if stat.S_ISDIR(meta.st_mode):
                    check(key in dirs, "unexpected-directory")
                    visit(path)
                else:
                    check(key in files and stat.S_ISREG(meta.st_mode) and meta.st_nlink == 1, "unexpected-file")
                    result[key] = (meta.st_dev, meta.st_ino, meta.st_size, meta.st_ctime_ns)

    visit(root)
    check(result.keys() == files, "missing-file")
    return result


def verify(args):
    for pin in (args.marker_sha256, args.license_sha256, args.notices_sha256):
        check(re.fullmatch("[a-f0-9]{64}", pin) and pin != "0" * 64, "policy-hash")
    check(not args.root.is_symlink() and args.root.is_dir() and
          not any(parent.is_symlink() for parent in args.root.parents), "root")
    root = args.root.resolve(strict=True)
    files = expected(args.platform)
    before = inventory(root, files)
    forbidden, allowed = policies(args, root)
    public = None
    if args.platform == "apple":
        check(args.public_header and not args.public_header.resolve(strict=True).is_relative_to(root), "header-required")
        public = inspect_file(args.public_header, MIB)
        check(b"/*" not in public and b"//" not in public and b"\\\n" not in public and b"\0" not in public,
              "header-comment")
        declarations = set(re.findall(rb"\b(vortx_[a-z0-9_]+)\s*\(", public))
        check(declarations == {key[1:] for key in BASE | SERVER}, "header-exports")
    attribution_pins = {NOTICE: args.notices_sha256, LICENSE: args.license_sha256}
    results, hashes, manifest = {}, {}, None
    for key in sorted(files):
        path = root / key
        check(path.resolve(strict=True) == path, "link")
        binary = key.endswith((".a", ".so")) or key == DAEMON
        data = inspect_file(path, (384 if binary else 32) * MIB)
        hashes[key] = digest(data)
        try:
            relative = scan_bytes(data, forbidden, allowed, binary=binary, plist=key == XC + "/Info.plist",
                                  pinned_attribution=attribution_pins.get(key) == hashes[key])
            exports = 0
            if key.endswith(".a"):
                exports = archive(data, SLICES[path.parent.name], allowed)
            elif key == DAEMON:
                names = macho(data, 1, executable=True)
                check(names <= {b"_main", b"__mh_execute_header"} | allowed["daemon_exports"], "daemon-exports")
                exports = len(names)
            elif key.endswith(".so"):
                exports = elf(data, path.parent.name, allowed)
            elif key.endswith(".h"):
                check(data == public, "header-diff")
            elif key.endswith(".modulemap"):
                check(re.fullmatch(rb'\s*module\s+VortxEngine\s*\{\s*header\s+"vortx_ffi.h"\s*export\s*\*\s*}\s*', data),
                      "module")
            elif key.endswith(".plist"):
                plist = plistlib.loads(data)
                check(isinstance(plist, dict) and plist.get("AvailableLibraries") and
                      data == plistlib.dumps(plist, fmt=plistlib.FMT_XML, sort_keys=True), "plist")
                scan(json.dumps(plist, ensure_ascii=False).encode(), forbidden, allowed)
            elif key.endswith("ENGINE-BUNDLE.txt"):
                check(re.fullmatch(rb"[\x21-\x7e]{1,128}\n", data) and
                      hashes[key] == args.marker_sha256, "marker")
            elif key == MANIFEST:
                manifest = json.loads(data.decode("utf-8"), object_pairs_hook=no_duplicate_keys)
                scan(json.dumps(manifest, ensure_ascii=False).encode(), forbidden, allowed)
            else:
                check(data.decode("utf-8").strip() and b"\x00" not in data, "attribution")
        except Rejected as failure:
            raise Rejected(f"{failure} file-sha256={hashes[key]}") from None
        results[key] = {"sha256": hashes[key], "size_bytes": len(data), "externals": exports,
                        "relative_crate_paths_sha256": sorted(relative)}
    check(isinstance(manifest, dict) and set(manifest) == {
              "schema", "platform", "engine_revision", "recipe", "tag", "license_sha256", "marker_sha256", "files"
          } and type(manifest["schema"]) is int and manifest["schema"] == 1 and
          manifest["marker_sha256"] == args.marker_sha256 and
          re.fullmatch("[a-f0-9]{40}", manifest["engine_revision"]) and manifest["engine_revision"] != "0" * 40 and
          manifest["tag"] == "engine-" + manifest["engine_revision"][:12] + "-r1" and
          manifest.get("platform") == args.platform and
          type(manifest.get("recipe")) is int and manifest["recipe"] == args.recipe and
          manifest["license_sha256"] == hashes[LICENSE] == args.license_sha256 and
          hashes[NOTICE] == args.notices_sha256 and
          manifest.get("files") == {k: v for k, v in hashes.items() if k != MANIFEST}, "manifest")
    check(before == inventory(root, files), "changed")
    return {"mode": args.platform, "recipe": args.recipe, "items": results}


class Arguments(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid disclosure arguments. Use --help for usage.\n")


def main(argv=None):
    parser = Arguments(description=__doc__, allow_abbrev=False)
    parser.add_argument("platform", choices=("apple", "android"))
    parser.add_argument("root", type=Path)
    parser.add_argument("--denylist", type=Path, required=True)
    parser.add_argument("--marker-sha256", required=True)
    parser.add_argument("--license-sha256", required=True)
    parser.add_argument("--notices-sha256", required=True)
    parser.add_argument("--allowlist", type=Path)
    parser.add_argument("--public-header", type=Path)
    parser.add_argument("--recipe", type=int, choices=(1,), default=1)
    parser.add_argument("--receipt", type=Path)
    args = parser.parse_args(argv)
    try:
        result = verify(args)
        if args.receipt:
            check(not args.receipt.resolve().is_relative_to(args.root.resolve()), "receipt")
            with args.receipt.open("x", encoding="utf-8") as output:
                json.dump(result, output, sort_keys=True)
                output.write("\n")
    except Rejected as failure:
        print(f"Disclosure refused ({failure})", file=sys.stderr)
        return 1
    except Exception:
        print("Disclosure refused (unreadable or malformed input)", file=sys.stderr)
        return 1
    for name in sorted([*SLICES, "daemon"] if args.platform == "apple" else ABIS):
        print(f"engine disclosure: PASS {args.platform} {name}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
