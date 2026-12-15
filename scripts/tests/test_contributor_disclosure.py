"""Synthetic release bytes only. No compilers, host tools or live SDK are required."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
from struct import pack
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("gate", Path(__file__).resolve().parents[1] /
                                              "verify-contributor-disclosure.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


def macho(platform, names, *, executable=False, extra=(), section=b"__text", minimum=14, unwind=None,
          locals_first=(), group=b"__TEXT", section_flags=0, content=bytes(4)):
    strings = bytearray(b"\0")
    records = bytearray()
    symbols = list(locals_first) + [(key, 0x0f, 0, 0) for key in sorted(names)]
    symbols.extend((key, info, 0, 0) for key, info in extra)
    for name, flags, descriptor, value in symbols:
        records += pack("<IBBHQ", len(strings), flags, 1, descriptor, value)
        strings += name + b"\0"
    start = 312 if unwind else 232
    payload = content + (bytes(4 + unwind[3]) if unwind else b"")
    segment = pack("<II16s4Q4I", 0x19, start - 80, b"__TEXT" if executable else b"",
                   0, len(payload), start, len(payload), 5, 5, 2 if unwind else 1, 0)
    segment += pack("<16s16sQQ8I", section, group, 0, len(content), start, 2, 0, 0, section_flags, 0, 0, 0)
    if unwind:
        group, label, flags, length = unwind
        segment += pack("<16s16sQQ8I", label, group, 8, length, start + 8, 3, 0, 0, flags, 0, 0, 0)
    version = pack("<6I", 0x32, 24, platform, minimum << 16, 0, 0)
    offset = start + len(payload)
    symbols = pack("<6I", 2, 24, offset, len(records) // 16, offset + len(records), len(strings))
    header = pack("<8I", 0xfeedfacf, 0x100000c, 0, 2 if executable else 1, 3, start - 32, 0, 0)
    return header + segment + version + symbols + payload + records + strings


def member(name, data):
    extended = name.ljust((len(name) + 3) // 4 * 4, b"\0")
    size = len(extended) + len(data)
    header = (b"#1/%d" % len(extended)).ljust(16) + b"0".ljust(12) + b"0".ljust(6) * 2
    header += b"100644".ljust(8) + str(size).encode().ljust(10) + b"\x60\n"
    return header + extended + data + b"\n" * (size % 2)


def archive(platform, *, obj=b"vortx_ffi_localized.o", omit=False, **kwargs):
    names = sorted(gate.BASE if platform == 1 else gate.BASE | gate.SERVER)
    if omit:
        names.pop()
    strings = b"".join(key + b"\0" for key in names)

    def index(offset):
        table = b"".join(pack("<II", strings.index(key + b"\0"), offset) for key in names)
        return member(b"__.SYMDEF SORTED", pack("<I", len(table)) + table + pack("<I", len(strings)) + strings)

    return (b"!<arch>\n" + index(8 + len(index(0))) +
            member(obj, macho(platform, names, **kwargs)))


def elf(abi, *, extra=(), section=b".text", omit=b""):
    bits, machine = gate.ABIS[abi]
    wide = bits == 2
    ehsize, stride, symsize = (64, 64, 24) if wide else (52, 40, 16)
    sh = b"\0.shstrtab\0.dynstr\0.dynsym\0" + section + b"\0"
    strings = bytearray(b"\0")
    symbols = bytearray(symsize)
    exports = sorted(name for name in gate.JNI if not (omit and name.endswith(omit)))
    for name, info in [(name, 0x12) for name in exports] + list(extra):
        symbols += (pack("<IBBHQQ", len(strings), info, 0, 4, 0, 4) if wide else
                    pack("<IIIBBH", len(strings), 0, 4, info, 0, 4))
        strings += name + b"\0"

    def entry(name, kind, at, length, link=0, size=0):
        return pack("<IIQQQQIIQQ" if wide else "<10I", sh.index(name + b"\0"), kind, 0, 0, at,
                    length, link, 0, 1, size)

    data = b"\x7fELF" + bytes([bits, 1, 1]) + bytes(9)
    data += pack("<HHIQQQIHHHHHH" if wide else "<HHIIIIIHHHHHH",
                 3, machine, 1, 0, 0, ehsize, 0, ehsize, 0, 0, stride, 5, 1)
    start = ehsize + stride * 5
    data += bytes(stride) + entry(b".shstrtab", 3, start, len(sh))
    data += entry(b".dynstr", 3, start + len(sh), len(strings))
    data += entry(b".dynsym", 11, start + len(sh) + len(strings), len(symbols), 2, symsize)
    return data + entry(section, 1, start + len(sh + strings + symbols), 4) + sh + strings + symbols + bytes(4)


class DisclosureTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.work = Path(folder.name).resolve()
        self.sdk = self.work / "sdk"
        self.denied = b"fixture-restricted-text"
        self.marker = b"example-distribution\n"
        self.license = b"Fixture distribution terms.\n"
        self.notices = b"Attributed text for fixture.\n"
        self.denylist = self.work / "local-denials"
        self.denylist.write_bytes(self.denied + b"\n")
        self.denylist.chmod(0o600)
        self.allowed = self.work / "reviewed"
        self.allowed.write_text("{}")
        self.allowed.chmod(0o600)
        self.receipt = self.work / "output"
        self.header = self.work / "public.h"
        self.header.write_bytes(b"".join(b"void " + key[1:] + b"(void);\n" for key in sorted(gate.BASE | gate.SERVER)))

    def populate(self, platform):
        self.platform = platform
        for key in sorted(gate.expected(platform)):
            path = self.sdk / key
            path.parent.mkdir(exist_ok=True, parents=True)
            if key.endswith(".a"):
                value = archive(gate.SLICES[path.parent.name])
            elif key.endswith(".so"):
                value = elf(path.parent.name)
            elif key == gate.DAEMON:
                value = macho(1, {b"_main"}, executable=True)
            elif key.endswith(".h"):
                value = self.header.read_bytes()
            elif key.endswith(".modulemap"):
                value = b'module VortxEngine {\nheader "vortx_ffi.h"\nexport *\n}\n'
            elif key.endswith(".plist"):
                value = plistlib.dumps({"AvailableLibraries": [{"LibraryIdentifier": k} for k in gate.SLICES]},
                                       fmt=plistlib.FMT_XML)
            elif key.endswith("ENGINE-BUNDLE.txt"):
                value = self.marker
            elif key == gate.LICENSE:
                value = self.license
            else:
                value = self.notices
            path.write_bytes(value)
        self.refresh()

    def refresh(self):
        files = {name: gate.digest((self.sdk / name).read_bytes()) for name in gate.expected(self.platform)
                 if name != gate.MANIFEST}
        manifest = {"schema": 1, "platform": self.platform, "recipe": 1, "files": files,
                    "engine_revision": "a" * 40, "license_sha256": files[gate.LICENSE],
                    "tag": "engine-" + "a" * 12 + "-r1", "marker_sha256": gate.digest(self.marker)}
        (self.sdk / gate.MANIFEST).write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")

    def invoke(self, *, ok=False, extra=()):
        args = [self.platform, str(self.sdk), "--denylist", str(self.denylist), "--allowlist", str(self.allowed),
                "--marker-sha256", gate.digest(self.marker), "--license-sha256", gate.digest(self.license),
                "--notices-sha256", gate.digest(self.notices)]
        if self.platform == "apple":
            args.extend(("--public-header", str(self.header)))
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = gate.main(args + list(extra))
        message = out.getvalue() + err.getvalue()
        self.assertNotIn(self.denied.decode(), message.lower())
        self.assertNotIn(str(self.work), message)
        if ok:
            self.assertEqual(status, 0, message)
            self.assertEqual(len(out.getvalue().splitlines()), 6 if self.platform == "apple" else 3)
            self.assertEqual(err.getvalue(), "")
        else:
            self.assertEqual(status, 1, message)
            self.assertEqual(out.getvalue(), "")
        return message

    def test_complete_apple_gate_and_safe_receipt(self):
        self.populate("apple")
        self.invoke(ok=True, extra=("--receipt", str(self.receipt)))
        receipt = json.loads(self.receipt.read_text())
        self.assertEqual(len(receipt["items"]), 21)
        item = receipt["items"][gate.XC + "/ios-arm64/libvortx_ffi.a"]
        self.assertEqual(item["size_bytes"], len(archive(2)))
        self.assertEqual(item["externals"], 24)
        self.assertNotIn(self.denied, self.receipt.read_bytes())
        self.invoke(extra=("--receipt", str(self.receipt)))

    def test_archive_checks_every_member_and_debug_table(self):
        self.populate("apple")
        path = self.sdk / gate.XC / "tvos-arm64" / "libvortx_ffi.a"
        for invalid in [archive(3, extra=[(b"_local", 0xe)]), archive(3, extra=[(b"stab", 0x66)]),
                        archive(3, obj=b"unapproved.o"), archive(3, omit=True), archive(3, section=b"__debug_str"),
                        archive(3) + member(b"vortx_ffi_localized.o", b"unrecognized"),
                        archive(3) + member(b"s.o", self.denied), archive(7), archive(3)[:-11]]:
            path.write_bytes(invalid)
            self.refresh()
            self.invoke()
        path.write_bytes(archive(3, extra=[(b"ltmp0", 0xe)]))
        self.refresh()
        self.invoke(ok=True)

    def test_dynamic_exports_are_checked_independently_of_the_static_table(self):
        # Terminal size, child count, suffix, offset, terminal (flags and address), no children.
        self.assertEqual(gate.export_names(b"\0\1_main\0\x09\x02\0\1\0"), {b"_main"})
        with self.assertRaises(gate.Rejected):
            gate.export_names(b"\0\1x\0\0")

    def test_darwin_linker_locals_and_compact_unwind_are_object_only(self):
        self.populate("apple")
        path = self.sdk / gate.XC / "ios-arm64" / "libvortx_ffi.a"
        unwind = (b"__LD", b"__compact_unwind", 0x02000000, 32)
        path.write_bytes(archive(2, locals_first=[(b"l001", 0xe, 0, 0), (b"l002", 0xe, 0, 1),
                                                  (b"l003", 0xe, 0, 2)], unwind=unwind))
        self.refresh()
        self.invoke(ok=True)
        for name, flags in [(b"l00", 0xe), (b"l000", 0xe), (b"l0001", 0xe), (b"L001", 0xe),
                            (b"l001_extra", 0xe), (b"l001", 0x1e), (b"l001", 2), (b"l001", 0xf)]:
            path.write_bytes(archive(2, extra=[(name, flags)]))
            self.refresh()
            self.invoke()
        for invalid in [(b"__LDx", *unwind[1:]), (b"__LD", b"__compact_unwinX", *unwind[2:]),
                        (*unwind[:2], 0x02000001, 32), (*unwind[:3], 31), (*unwind[:3], 0)]:
            path.write_bytes(archive(2, unwind=invalid))
            self.refresh()
            self.assertIn("debug-section", self.invoke())
        path.write_bytes(archive(2))
        for options in ({"extra": [(b"l001", 0xe)]}, {"extra": [(b"ltmp0", 0xe)]},
                        {"extra": [(b"", 0xe)]}, {"unwind": unwind}):
            (self.sdk / gate.DAEMON).write_bytes(macho(1, {b"_main"}, executable=True, **options))
            self.refresh()
            self.invoke()

    def test_ordinal_locals_require_exact_nlist_position_and_descriptor(self):
        self.populate("apple")
        path = self.sdk / gate.XC / "ios-arm64" / "libvortx_ffi.a"
        locals_ = [(f"l{i:03}".encode(), 0x0e, 0x20, 0) for i in range(1, 1000)]
        locals_ += [(b"l1000", 0x1e, 0, 1), (b"l1001", 0x1e, 0xa0, 2)]
        path.write_bytes(archive(2, locals_first=locals_))
        self.refresh()
        self.invoke(ok=True)
        for bad in [(b"l1001", 0x1e, 0, 0), (b"l01000", 0x1e, 0, 0), (b"l1000", 0x1e, 0x20, 0),
                    (b"l1000", 0x0e, 0xa0, 0), (b"l1000", 0x1f, 0, 0), (b"l1000", 0x11, 0, 0),
                    (b"l1000", 0x1e, 0, 4), (b"ltmp0", 0x1e, 0, 0), (b"l1000_extra", 0x1e, 0, 0)]:
            path.write_bytes(archive(2, locals_first=locals_[:999] + [bad]))
            self.refresh()
            self.invoke()

    def test_ordinal_string_labels_require_the_start_of_a_real_cstring(self):
        config = dict(section=b"__cstring", section_flags=2, content=b"ab\0\0",
                      locals_first=[(b"LC001", 0x1e, 0, 0), (b"LC002", 0x1e, 0, 3)])
        self.assertEqual(gate.macho(macho(2, set(), **config), 2), set())
        for change in [dict(group=b"__DATA"), dict(section=b"__cstringX"), dict(section_flags=0),
                       dict(content=b"abc\0"), dict(content=b"ab\0x"),
                       dict(locals_first=[(b"l001", 0x1e, 0, 0)]),
                       dict(locals_first=[(b"LC001", 0x1e, 0, 4)]),
                       dict(locals_first=[(b"LC002", 0x1e, 0, 0)]),
                       dict(locals_first=[(b"LC001", 0x0e, 0, 0)]),
                       dict(locals_first=[(b"LC001", 0x1e, 0xa0, 0)]),
                       dict(locals_first=[(b"LC001", 0x1f, 0, 0)])]:
            with self.assertRaises(gate.Rejected):
                gate.macho(macho(2, set(), **{**config, **change}), 2)
        with self.assertRaises(gate.Rejected):
            gate.macho(macho(1, set(), executable=True, **config), 1, executable=True)

    def test_external_pins_detect_substitution_even_with_new_self_consistent_hashes(self):
        self.populate("apple")
        marker = self.sdk / gate.XC / "ENGINE-BUNDLE.txt"
        marker.write_bytes(b"another-fixture\n")
        self.refresh()
        self.invoke()
        marker.write_bytes(self.marker)
        (self.sdk / gate.NOTICE).write_bytes(b"Substituted attribution.\n")
        self.refresh()
        self.invoke()
        (self.sdk / gate.NOTICE).write_bytes(self.notices)
        (self.sdk / gate.LICENSE).write_bytes(b"Different terms.\n")
        self.refresh()
        self.invoke()

    def test_plist_exempts_only_the_exact_standard_prologue_from_endpoint_review(self):
        self.populate("apple")
        path = self.sdk / gate.XC / "Info.plist"
        content = plistlib.loads(path.read_bytes())
        content["other"] = "https://service.invalid/"
        path.write_bytes(plistlib.dumps(content))
        self.refresh()
        self.invoke()
        del content["other"]
        path.write_bytes(plistlib.dumps(content).replace(b"DOCTYPE plist", b"DOCTYPE  plist"))
        self.refresh()
        self.invoke()
        path.write_bytes(plistlib.dumps(content))
        self.refresh()
        self.denylist.write_bytes(b"DOCTYPE plist")
        self.invoke()

    def test_daemon_platform_version_and_local_names(self):
        self.populate("apple")
        for data in [macho(1, {b"_main"}, executable=True, minimum=11),
                     macho(2, {b"_main"}, executable=True),
                     macho(1, {b"_main"}, executable=True, extra=[(b"local", 0xe)]),
                     macho(1, {b"_main", b"_unexpected"}, executable=True),
                     macho(1, {b"_main"}, executable=True) + self.denied]:
            (self.sdk / gate.DAEMON).write_bytes(data)
            self.refresh()
            self.invoke()

    def test_header_and_module_are_public_only(self):
        self.populate("apple")
        header = self.sdk / gate.XC / "ios-arm64" / "Headers/vortx/vortx_ffi.h"
        header.write_bytes(self.header.read_bytes() + b"\n")
        self.refresh()
        self.invoke()
        original = self.header.read_bytes()
        for kind in (b"// text", b"/* text */"):
            self.header.write_bytes(original + kind)
            for path in self.sdk.rglob("*.h"):
                path.write_bytes(self.header.read_bytes())
            self.refresh()
            self.invoke()
        self.header.write_bytes(original)
        for path in self.sdk.rglob("*.h"):
            path.write_bytes(original)
        header.with_name("module.modulemap").write_bytes(b'header "other.h"')
        self.refresh()
        self.invoke()

    def test_all_abis_and_exports_including_nonfirst_entries(self):
        self.assertIn(b"Java_com_vortx_android_engine_VortxServer_nativeRecoverV1", gate.JNI)
        self.populate("android")
        self.invoke(ok=True)
        abi = "armeabi-v7a"
        path = self.sdk / "jniLibs" / abi / "libvortx_ffi.so"
        for data in [elf(abi, omit=b"nativeRecoverV1"), elf(abi, omit=b"nativeProtectedV1"),
                     elf("x86_64"), elf(abi, section=b".zdebug_info"),
                     elf(abi, section=b".gnu_debugdata"), elf(abi, section=b".symtab"),
                     elf(abi, extra=[(b"unexpected", 0x12)]), elf(abi, extra=[(b"local", 2)]),
                     elf(abi)[:100], bytes(64), elf(abi) + self.denied]:
            path.write_bytes(data)
            self.refresh()
            self.invoke()

    def test_shared_rules_apply_to_text_and_binary_without_exposing_the_match(self):
        self.populate("android")
        path = self.sdk / gate.NOTICE
        for value in [self.denied.upper(), self.denied, b"/Users/fixture/work",
                      b"\\home\\fixture\\work", b"C:\\workspace\\fixture\\item",
                      b".cargo/registry/src", b".rustup/toolchains", b"fixture.unstripped",
                      b"Bearer " + b"z" * 36, b"api_key=" + b"z" * 24,
                      b"https://service.invalid/api", b"crates/example/src/detail.rs"]:
            self.notices = b"Attribution\n" + value
            path.write_bytes(self.notices)
            self.refresh()
            message = self.invoke()
            self.assertNotIn(value.decode(), message)
        self.notices = b"Attribution\n"
        path.write_bytes(self.notices)
        binary = self.sdk / "jniLibs/x86_64/libvortx_ffi.so"
        for encoding in ("utf-16-le", "utf-16-be"):
            binary.write_bytes(elf("x86_64") + self.denied.decode().encode(encoding))
            self.refresh()
            self.invoke()

    def test_reviewed_public_attribution_stays_intact_and_cannot_override_private_denial(self):
        self.populate("android")
        text = b"Attribution https://notice.invalid/terms\n"
        notice = self.sdk / gate.NOTICE
        self.notices = text
        notice.write_bytes(text)
        self.refresh()
        self.invoke()
        self.allowed.write_text(json.dumps({"hosts": ["notice.invalid"]}))
        self.invoke(ok=True)
        self.assertEqual(notice.read_bytes(), text)
        self.denylist.write_bytes(b"notice.invalid\n")
        self.invoke()

    def test_credit_link_with_closing_parenthesis_requires_exact_review(self):
        self.populate("android")
        self.notices = b"Copyright (see https://credit.invalid)\n"
        (self.sdk / gate.NOTICE).write_bytes(self.notices)
        self.refresh()
        self.allowed.write_text(json.dumps({"hosts": ["credit.invalid"]}))
        self.assertIn("endpoint", self.invoke())
        self.allowed.write_text(json.dumps({"hosts": ["credit.invalid)"]}))
        self.invoke(ok=True)
        for suffix in (b".other", b":443"):
            self.notices = b"Copyright (see https://credit.invalid)" + suffix + b"\n"
            (self.sdk / gate.NOTICE).write_bytes(self.notices)
            self.refresh()
            self.assertIn("endpoint", self.invoke())
        self.allowed.write_text(json.dumps({"daemon_exports": ["credit.invalid)"]}))
        self.assertIn("policy", self.invoke())

    def test_attribution_approval_never_authorizes_a_binary_endpoint(self):
        self.populate("android")
        self.notices = b"Attribution https://notice.invalid/terms\n"
        self.license = b"License https://notice.invalid/license\n"
        (self.sdk / gate.NOTICE).write_bytes(self.notices)
        (self.sdk / gate.LICENSE).write_bytes(self.license)
        self.allowed.write_text(json.dumps({"hosts": ["notice.invalid"]}))
        self.refresh()
        self.invoke(ok=True)
        path = self.sdk / "jniLibs/x86_64/libvortx_ffi.so"
        original = path.read_bytes()
        for suffix in (b"https://notice.invalid/terms", b"https://notice.invalid:8080/extra",
                       "https://notice.invalid/license".encode("utf-16-le")):
            path.write_bytes(original + suffix)
            self.refresh()
            self.assertIn("endpoint", self.invoke())
        path.write_bytes(original)
        self.refresh()
        self.invoke(ok=True)

    def test_private_inventory_binds_the_whole_binary_view_location_and_bytes(self):
        self.populate("android")
        path = self.sdk / "jniLibs/x86_64/libvortx_ffi.so"
        address = b"https://provider.invalid"
        library = path.read_bytes() + b"\0" + address + b"/service\0"
        path.write_bytes(library)
        self.refresh()
        self.invoke()

        def reference(view, offset):
            record = f"v1 {gate.digest(library)} {view} URL {offset} {len(address)} {gate.digest(address)}"
            return gate.digest(record.encode("ascii"))

        raw = reference("raw", library.index(address))
        flat = reference("nul_removed", library.replace(b"\0", b"").index(address))
        refs = sorted([raw, flat])
        pin = gate.digest(("\n".join(refs) + "\n").encode("ascii"))
        self.allowed.write_text(json.dumps({"binary_references_sha256": refs}))
        self.assertIn("binary-policy", self.invoke())  # Self-approval is insufficient.
        with patch.object(gate, "BINARY_REFERENCE_SET", pin):
            self.invoke(ok=True)
            for wrong in (refs[:-1], refs + [raw], [raw, "a" * 64], []):
                self.allowed.write_text(json.dumps({"binary_references_sha256": wrong}))
                self.assertIn("binary-policy", self.invoke())
            self.allowed.write_text(json.dumps({"binary_references_sha256": refs}))
            for changed in (library + b"\0", library.replace(address, address.upper()), library + address):
                path.write_bytes(changed)
                self.refresh()
                self.assertIn("endpoint", self.invoke())
            path.write_bytes(library)
            self.refresh()
            self.denylist.write_bytes(b"provider.invalid\n")
            self.assertIn("literal", self.invoke())

        for incomplete in ([raw], [flat], [raw, reference("nul_removed", 0)]):
            self.allowed.write_text(json.dumps({"binary_references_sha256": incomplete}))
            self.denylist.write_bytes(self.denied + b"\n")
            wrong_pin = gate.digest(("\n".join(sorted(incomplete)) + "\n").encode("ascii"))
            with patch.object(gate, "BINARY_REFERENCE_SET", wrong_pin):
                self.assertIn("endpoint", self.invoke())

    def test_private_review_never_skips_other_hazards_or_denials(self):
        coincidence = b"key.local/"
        data = b"prefix " + coincidence
        pin = gate.digest(data)
        record = f"v1 {pin} raw private-host 7 {len(coincidence)} {gate.digest(coincidence)}"
        approved = {"binary_references_sha256": {gate.digest(record.encode("ascii")).encode("ascii")}}
        self.assertEqual(gate.scan_bytes(data, set(), approved, binary=True), set())
        with self.assertRaisesRegex(gate.Rejected, "literal"):
            gate.scan_bytes(data, {coincidence}, approved, binary=True)
        with self.assertRaisesRegex(gate.Rejected, "private-host"):
            gate.scan_bytes(data, set(), approved, pinned_attribution=True)
        for hazard in (b"token=abcdefghijklmnopqrst", b"new.internal/", b"/Users/name/",
                       b"file.rmeta\0", b".git/config", b"https://user@host.invalid", b"api_key=" + b"x" * 32):
            with self.assertRaises(gate.Rejected):
                gate.scan_bytes(hazard, set(), approved, binary=True)

    def test_exact_layout_links_and_io_failures_block_every_pass(self):
        self.populate("android")
        notice = self.sdk / gate.NOTICE
        for name in ("unknown.dSYM", "fixture.o", "staging"):
            other = self.sdk / name
            other.mkdir()
            self.invoke()
            other.rmdir()
        with patch.object(gate.os, "scandir", side_effect=PermissionError(self.denied.decode())):
            self.invoke()
        notice.unlink()
        self.invoke()
        notice.symlink_to(self.denylist)
        self.invoke()
        notice.unlink()
        os.link(self.denylist, notice)
        self.invoke()

    def test_invalid_policy_and_hash_fail_without_partial_success(self):
        self.populate("android")
        self.denylist.write_bytes(b"")
        self.invoke()
        self.denylist.write_bytes(self.denied)
        self.denylist.chmod(0o644)
        self.invoke()
        self.denylist.chmod(0o600)
        self.allowed.write_text('{"hosts":["*"]}')
        self.invoke()
        self.allowed.write_text("{}")
        (self.sdk / gate.LICENSE).write_bytes(b"unreviewed change")
        self.invoke()
        self.denylist.unlink()
        self.invoke()


if __name__ == "__main__":
    unittest.main()
