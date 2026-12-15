"""In-memory binary shapes only. No SDK, network, or executable fixture."""

import contextlib
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import stat
import struct
import sys
import tempfile
import unittest
from unittest import mock
import warnings
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import contributor_bundle as bundle


REVISION = "0123456789" * 4
HEADER = b"int example(void);\n"
MARKER = b"example-distribution\n"
LICENSE = b"Test licence\n"
NOTICES = b"Test notices\n"
SLICES = {"ios-arm64": 2, "ios-arm64-simulator": 7, "tvos-arm64": 3,
          "tvos-arm64-simulator": 8, "macos-arm64": 1}
ABIS = {"arm64-v8a": (2, 183), "armeabi-v7a": (1, 40), "x86_64": (2, 62)}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def elf(elf_class, machine):
    # Little-endian shared object with a load segment, dynamic segment and Android SDK note.
    wide = elf_class == 2
    length, stride = (64, 56) if wide else (52, 32)
    note = struct.pack("<III8sI", 8, 4, 1, b"Android", 26)
    data = bytearray(length + 3 * stride + len(note))
    data[:7] = b"\x7fELF" + bytes((elf_class, 1, 1))
    struct.pack_into("<HHI", data, 16, 3, machine, 1)
    struct.pack_into("<Q" if wide else "<I", data, 32 if wide else 28, length)
    struct.pack_into("<HHH", data, 52 if wide else 40, length, stride, 3)
    for i, (kind, offset, size) in enumerate(((1, 0, len(data)), (2, 0, length), (4, len(data) - len(note), len(note)))):
        start = length + i * stride
        if wide:
            struct.pack_into("<II6Q", data, start, kind, 5, offset, 0, 0, size, size, 4)
        else:
            struct.pack_into("<8I", data, start, kind, offset, 0, 0, size, size, 5, 4)
    data[-len(note):] = note
    return bytes(data)


def macho(platform, kind):
    return (struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, kind, 1, 24, 0, 0)
            + struct.pack("<6I", 0x32, 24, platform, 14 << 16, 18 << 16, 0))


def archive(platform):
    body = macho(platform, 1)
    return b"!<arch>\n" + b"sample.o/".ljust(48) + str(len(body)).encode().ljust(10) + b"\x60\n" + body


class ContributorBundleTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.directory = Path(work.name).resolve()
        self.out = self.directory / "out"
        self.out.mkdir()
        self.platform = "android"

    def cli(self, command, path, *options, ok=True, revision=REVISION, recipe="1", header=HEADER,
            marker=MARKER, licence=LICENSE, notices=NOTICES):
        stdout, stderr = io.StringIO(), io.StringIO()
        args = [command, self.platform, str(path), "--revision", revision, "--recipe", recipe,
                "--marker-sha256", digest(marker), "--license-sha256", digest(licence),
                "--notices-sha256", digest(notices)]
        if self.platform == "apple":
            args += ["--header-sha256", digest(header)]
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            rc = bundle.main(args + list(map(str, options)))
        self.assertEqual(rc == 0, ok, stderr.getvalue())
        return stdout.getvalue()

    def tree(self, platform="android"):
        self.platform = platform
        self.root = self.directory / platform
        self.root.mkdir()
        (self.root / "ENGINE-BINARY-LICENSE.md").write_bytes(LICENSE)
        (self.root / "ENGINE-THIRD-PARTY-NOTICES.txt").write_bytes(NOTICES)
        if platform == "android":
            for abi, identity in ABIS.items():
                folder = self.root / "jniLibs" / abi
                folder.mkdir(parents=True)
                (folder / "libvortx_ffi.so").write_bytes(elf(*identity))
        else:
            self.framework = self.root / "VortxEngine.xcframework"
            libraries = []
            for name, code in SLICES.items():
                folder = self.framework / name
                headers = folder / "Headers/vortx"
                headers.mkdir(parents=True)
                (folder / "libvortx_ffi.a").write_bytes(archive(code))
                (headers / "vortx_ffi.h").write_bytes(HEADER)
                (headers / "module.modulemap").write_bytes(
                    b'module VortxEngine {\n    header "vortx_ffi.h"\n    export *\n}\n')
                library = dict(LibraryIdentifier=name, SupportedArchitectures=["arm64"],
                               HeadersPath="Headers", LibraryPath="libvortx_ffi.a",
                               SupportedPlatform=name.split("-")[0])
                if name.endswith("-simulator"):
                    library["SupportedPlatformVariant"] = "simulator"
                libraries.append(library)
            (self.framework / "Info.plist").write_bytes(plistlib.dumps(dict(
                AvailableLibraries=libraries, CFBundlePackageType="XFWK", XCFrameworkFormatVersion="1.0")))
            (self.framework / "ENGINE-BUNDLE.txt").write_bytes(MARKER)
            (self.root / "vortx-streaming-server").write_bytes(macho(1, 2))
        self.receipt = self.root / "BUNDLE-RECEIPT.json"
        self.receipt.write_text(self.cli("receipt", self.root), encoding="ascii")
        self.cli("validate", self.root)

    def pack(self):
        line = self.cli("pack", self.root, "--output", self.out)
        self.asset = self.out / ("vortx-engine-" + self.platform + "-" + REVISION[:12] + "-r1.zip")
        self.pin = digest(self.asset.read_bytes())
        self.assertEqual(line, self.pin + "  " + self.asset.name + "\n")
        self.assertEqual(Path(str(self.asset) + ".sha256").read_text(), line)
        self.cli("verify", self.asset, "--sha256", self.pin)

    def test_both_platforms_round_trip_and_modes(self):
        for platform, count in (("apple", 21), ("android", 6)):
            self.tree(platform)
            self.pack()
            with zipfile.ZipFile(self.asset) as z:
                self.assertEqual(len(z.namelist()), count)
                self.assertEqual(z.namelist(), sorted(z.namelist()))
                for entry in z.infolist():
                    self.assertTrue(entry.filename.startswith("vortx-engine-" + platform + "/"))
                    self.assertEqual(entry.date_time, (1980, 1, 1, 0, 0, 0))
                    self.assertFalse(entry.extra or entry.comment)
            destination = self.directory / ("staged-" + platform)
            self.cli("unpack", self.asset, "--output", destination, "--sha256", self.pin)
            self.cli("validate", destination)
            for file in self.root.rglob("*"):
                if file.is_file():
                    copy = destination / file.relative_to(self.root)
                    self.assertEqual(copy.read_bytes(), file.read_bytes())
                    expected = 0o755 if file.name == "vortx-streaming-server" else 0o644
                    self.assertEqual(stat.S_IMODE(copy.stat().st_mode), expected)
            self.cli("unpack", self.asset, "--output", destination, "--sha256", self.pin, ok=False)
            self.cli("validate", destination)

    def test_policy_pins_are_external_and_required_even_when_archive_matches(self):
        for platform in ("apple", "android"):
            self.tree(platform)
            doc = json.loads(self.receipt.read_bytes())
            self.assertEqual(doc["marker_sha256"], digest(MARKER))
            self.assertEqual(doc["license_sha256"], digest(LICENSE))
            self.assertEqual(doc["files"]["ENGINE-THIRD-PARTY-NOTICES.txt"], digest(NOTICES))
            self.assertNotIn("license", doc)
            self.assertNotIn(MARKER.strip(), self.receipt.read_bytes())
            self.pack()
            for changed in ({"marker": b"other\n"}, {"licence": b"other\n"}, {"notices": b"other\n"}):
                self.cli("validate", self.root, ok=False, **changed)
                self.cli("verify", self.asset, "--sha256", self.pin, ok=False, **changed)
            self.receipt.unlink()
            self.cli("receipt", self.root, licence=b"other\n", ok=False)
            self.cli("receipt", self.root, notices=b"other\n", ok=False)
            if platform == "apple":
                self.cli("receipt", self.root, marker=b"other\n", ok=False)
                for bad in (b"\n", b"no-line-ending", b"first\nsecond\n", b"space here\n", b"x" * 129 + b"\n"):
                    (self.framework / "ENGINE-BUNDLE.txt").write_bytes(bad)
                    self.cli("receipt", self.root, marker=bad, ok=False)

    def test_invalid_arguments_never_echo_values(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as raised:
            bundle.main(["validate", "unknown-platform-sentinel", "untrusted-path-sentinel"])
        self.assertEqual(raised.exception.code, 2)
        self.assertNotIn("sentinel", out.getvalue() + err.getvalue())

    def test_reproducible_archive_and_nonreplacement(self):
        self.tree()
        self.pack()
        first = self.pin
        self.cli("pack", self.root, "--output", self.out, ok=False)
        self.assertEqual(first, digest(self.asset.read_bytes()))
        self.out = self.directory / "another"
        self.out.mkdir()
        for path in self.root.rglob("*"):
            os.utime(path, (1, 1))
            if path.is_file():
                path.chmod(0o600)
        self.pack()
        self.assertEqual(first, self.pin)

    def test_wrong_inputs_unknown_fields_or_stale_payload(self):
        self.tree()
        for revision in ("f" * 40, REVISION[:-1], "A" * 40, "x" * 40):
            self.cli("validate", self.root, revision=revision, ok=False)
        for recipe in ("0", "01", "2"):
            self.cli("validate", self.root, recipe=recipe, ok=False)
        original = self.receipt.read_text()
        doc = json.loads(original)
        for altered in (dict(doc, extra=True), dict(doc, license_sha256="g" * 64),
                        dict(doc, recipe=True), dict(doc, files={})):
            self.receipt.write_text(json.dumps(altered, sort_keys=True, indent=2) + "\n")
            self.cli("validate", self.root, ok=False)
        self.receipt.write_text(original.replace("{", '{"schema":1,', 1))
        self.cli("validate", self.root, ok=False)
        self.receipt.write_text(original)
        (self.root / "ENGINE-THIRD-PARTY-NOTICES.txt").write_text("changed")
        self.cli("pack", self.root, "--output", self.out, ok=False)
        self.assertEqual([], list(self.out.iterdir()))

    def test_extra_missing_symlink_hardlink_and_fifo(self):
        self.tree()
        other = self.directory / "other"
        other.write_bytes(LICENSE)
        extra = self.root / "jniLibs" / "host"
        extra.mkdir()
        self.cli("validate", self.root, ok=False)
        extra.rmdir()
        forbidden = self.root / "extra"
        forbidden.write_bytes(b"x")
        self.cli("validate", self.root, ok=False)
        forbidden.unlink()
        item = self.root / "ENGINE-BINARY-LICENSE.md"
        item.unlink()
        self.cli("validate", self.root, ok=False)
        for make in (lambda: item.symlink_to(other), lambda: os.link(other, item), lambda: os.mkfifo(item)):
            make()
            self.cli("validate", self.root, ok=False)
            item.unlink()
        self.assertEqual(other.read_bytes(), LICENSE)

    def test_no_renamed_or_wrong_platform_binaries_even_before_receipt(self):
        self.tree()
        self.receipt.unlink()
        for data in (b"not compiled", macho(1, 2), elf(1, 40), elf(2, 62).replace(b"Android", b"Missing")):
            (self.root / "jniLibs/x86_64/libvortx_ffi.so").write_bytes(data)
            self.cli("receipt", self.root, ok=False)
        self.tree("apple")
        self.cli("validate", self.root, header=b"other", ok=False)
        self.receipt.unlink()
        member = self.framework / "ios-arm64/libvortx_ffi.a"
        for data in (b"!<arch>\n", archive(7), archive(2) + archive(2)[8:]):
            member.write_bytes(data)
            self.cli("receipt", self.root, ok=False)
        member.write_bytes(archive(2))
        info = self.framework / "Info.plist"
        doc = plistlib.loads(info.read_bytes())
        info.write_bytes(info.read_bytes().replace(b"<dict>", b"<dict><!-- ignored -->", 1))
        self.cli("receipt", self.root, ok=False)
        info.write_bytes(b"<?xml")
        self.cli("receipt", self.root, ok=False)
        doc["AvailableLibraries"][0]["HeadersPath"] = "../headers"
        info.write_bytes(plistlib.dumps(doc))
        self.cli("receipt", self.root, ok=False)

    def test_framework_plist_rejects_declarations_before_parsing_and_normalizes_errors(self):
        self.tree("apple")
        raw = (self.framework / "Info.plist").read_bytes()
        self.assertEqual(bundle.limit(bundle.FRAMEWORK + "/Info.plist"), 64 * 1024)
        with mock.patch.object(plistlib, "loads", wraps=plistlib.loads) as parse:
            bundle.check_plist(raw)
            self.assertTrue(parse.call_args.args[0].startswith(b"<plist "))
        for altered in (raw.replace(b"UTF-8", b"UTF-16"), raw.replace(b"Apple//DTD", b"Other//DTD"),
                        raw.replace(b"<dict>", b"<!DOCTYPE plist><dict>", 1),
                        raw.replace(b"<dict>", b'<!ENTITY value "x"><dict>', 1),
                        raw.replace(b"<dict>", b"<?other x?><dict>", 1), raw.replace(b"XFWK", b"&#88;FWK"),
                        raw.replace(b"XFWK", b"X\0FWK"), raw + b" " * 65536, raw + b"<dict/>" * 512):
            with self.subTest(length=len(altered)), mock.patch.object(plistlib, "loads") as parse:
                with self.assertRaises(bundle.ManifestError):
                    bundle.check_plist(altered)
                parse.assert_not_called()
        field = b"<key>CFBundlePackageType</key>\n\t<string>XFWK</string>"
        self.assertIn(field, raw)
        for altered in (raw[:-10], raw + b"\n", raw.replace(field, field + b"\n\t" + field),
                        raw.replace(b"<string>ios-arm64</string>", b"<array/>", 1)):
            with self.subTest(length=len(altered)), self.assertRaises(bundle.ManifestError):
                bundle.check_plist(altered)

    def test_digest_pin_and_parent_paths_before_unpack(self):
        self.tree()
        self.pack()
        dest = self.directory / "output"
        for pin in ("f" * 64, self.pin.upper(), self.pin[:-1], ""):
            self.cli("unpack", self.asset, "--output", dest, "--sha256", pin, ok=False)
            self.assertFalse(dest.exists())
        via = self.directory / "via"
        via.symlink_to(self.directory)
        self.cli("unpack", self.asset, "--output", via / "output", "--sha256", self.pin, ok=False)
        self.cli("validate", via / self.platform, ok=False)
        self.cli("verify", via / "out" / self.asset.name, "--sha256", self.pin, ok=False)
        self.assertFalse(dest.exists())

    def test_preserve_existing_sidecar_and_roll_back_interruption(self):
        self.tree()
        sidecar = self.out / ("vortx-engine-android-" + REVISION[:12] + "-r1.zip.sha256")
        sidecar.write_bytes(b"prior")
        self.cli("pack", self.root, "--output", self.out, ok=False)
        self.assertEqual([sidecar], list(self.out.iterdir()))
        self.assertEqual(sidecar.read_bytes(), b"prior")
        sidecar.unlink()
        self.pack()
        target = self.directory / "unpacked"
        with mock.patch.object(bundle.os, "fchmod", side_effect=[None, None, None, OSError("interrupted")]):
            self.cli("unpack", self.asset, "--output", target, "--sha256", self.pin, ok=False)
        self.assertFalse(target.exists())

    def test_even_repinned_noncanonical_zip_is_rejected_before_writing(self):
        self.tree()
        self.pack()
        with zipfile.ZipFile(self.asset) as z:
            rows = [(entry, z.read(entry)) for entry in z.infolist()]
        dest = self.directory / "outcome"
        for mutation in ("traversal", "absolute", "link", "missing", "extra", "changed", "duplicate",
                         "order", "comment", "compression", "trailer", "prefix", "local-name"):
            with self.subTest(mutation=mutation):
                members = copy.deepcopy(rows)
                entry = members[0][0]
                if mutation == "traversal":
                    entry.filename = "../escape"
                elif mutation == "absolute":
                    entry.filename = "/escape"
                elif mutation == "link":
                    entry.external_attr = (stat.S_IFLNK | 0o777) << 16
                elif mutation == "missing":
                    members.pop()
                elif mutation == "extra":
                    members.append(("extra", b"x"))
                elif mutation == "changed":
                    members[-1] = (members[-1][0], members[-1][1] + b"x")
                elif mutation == "duplicate":
                    members.append(members[0])
                elif mutation == "order":
                    members.reverse()
                elif mutation == "compression":
                    entry.compress_type = zipfile.ZIP_DEFLATED
                with warnings.catch_warnings(), zipfile.ZipFile(self.asset, "w") as z:
                    warnings.simplefilter("ignore", UserWarning)
                    for info, data in members:
                        z.writestr(info, data)
                    if mutation == "comment":
                        z.comment = b"extra"
                blob = self.asset.read_bytes()
                if mutation == "trailer":
                    blob += b"x"
                elif mutation == "prefix":
                    blob = b"x" + blob
                elif mutation == "local-name":
                    blob = blob[:30] + b"!" + blob[31:]
                self.asset.write_bytes(blob)
                self.cli("unpack", self.asset, "--output", dest, "--sha256", digest(blob), ok=False)
                self.assertFalse(dest.exists())
                self.assertFalse((self.directory / "escape").exists())


if __name__ == "__main__":
    unittest.main()
