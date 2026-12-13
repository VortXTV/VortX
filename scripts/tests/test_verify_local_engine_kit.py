"""Synthetic kits only. Exercise the real archive-boundary and local consumer CLIs."""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_contributor_bundle as fixture


SCRIPT = Path(__file__).resolve().parents[1] / "verify-local-engine-kit.py"
spec = importlib.util.spec_from_file_location("local_kit", SCRIPT)
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)
RECORD_ERROR = "Compatibility record rejected.\n"
KIT_ERROR = "Local engine kit rejected.\n"
CLI_ERROR = "Invalid local kit arguments.\n"


class LocalKitTests(unittest.TestCase):
    def setUp(self):
        # Reuse the producer's synthetic binary shapes and its actual pack, verify and unpack.
        self.source = fixture.ContributorBundleTests()
        self.source.setUp()
        self.addCleanup(self.source.doCleanups)
        self.base = self.source.directory
        self.record = self.base / "compatibility.json"

    def prepare(self, platform="android"):
        source = self.source
        source.tree(platform)
        source.pack()
        self.kit = self.base / ("kit-" + platform)
        source.cli("unpack", source.asset, "--output", self.kit, "--sha256", source.pin)
        self.doc = dict(schema=1, recipe=1, platform=platform, engine_revision=fixture.REVISION,
                        archive_sha256=source.pin, receipt_sha256=fixture.digest(source.receipt.read_bytes()),
                        marker_sha256=fixture.digest(fixture.MARKER), license_sha256=fixture.digest(fixture.LICENSE),
                        notices_sha256=fixture.digest(fixture.NOTICES))
        if platform == "apple":
            self.doc["header_sha256"] = fixture.digest(fixture.HEADER)
        self.write_record()

    def write_record(self, raw=None):
        data = json.dumps(self.doc).encode("ascii") if raw is None else raw
        self.record.write_bytes(data)
        self.pin = fixture.digest(data)

    def check(self, error=None, *, extra=(), **overrides):
        options = dict(platform=self.source.platform, kit=self.kit, record=self.record,
                       record_sha256=self.pin, revision=fixture.REVISION)
        options.update(overrides)
        argv = [sys.executable, "-IB", str(SCRIPT)]
        for key, value in options.items():
            if value is not None:
                argv.extend(("--" + key.replace("_", "-"), str(value)))
        result = subprocess.run(argv + list(extra), cwd=self.base, capture_output=True, text=True,
                                timeout=15, env={})
        self.assertEqual(result.returncode, 0 if not error else 2 if error == CLI_ERROR else 1, result.stderr)
        self.assertEqual(result.stdout, "" if error else "Local engine kit verified.\n")
        self.assertEqual(result.stderr, error or "")

    def test_both_platforms_recheck_without_archive_or_any_writes(self):
        for platform in ("android", "apple"):
            self.prepare(platform)
            self.source.asset.unlink()

            def contents():
                return {p: (p.stat().st_mtime_ns, p.read_bytes() if p.is_file() else None)
                        for p in self.base.rglob("*")}

            before = contents()
            self.check()
            self.check()
            self.assertEqual(contents(), before)

    def test_library_with_new_self_consistent_receipt_cannot_reauthorise_itself(self):
        self.prepare()
        so = self.kit / "jniLibs/arm64-v8a/libvortx_ffi.so"
        so.write_bytes(so.read_bytes() + b"changed")
        self.check(KIT_ERROR)
        receipt = self.kit / "BUNDLE-RECEIPT.json"
        receipt.unlink()
        receipt.write_text(self.source.cli("receipt", self.kit), encoding="ascii")
        self.source.cli("validate", self.kit)
        self.check(KIT_ERROR)
        # Rewriting the record as well still cannot replace the externally supplied digest.
        trusted = self.pin
        self.doc["receipt_sha256"] = fixture.digest(receipt.read_bytes())
        self.write_record()
        self.check(RECORD_ERROR, record_sha256=trusted)

    def test_strict_record_even_with_matching_byte_digest(self):
        self.prepare()
        original = dict(self.doc)
        for change in ({"schema": True}, {"recipe": 1.0}, {"recipe": 2}, {"extra": None},
                       {"header_sha256": "a" * 64}, {"receipt_sha256": None}, {"archive_sha256": "A" * 64},
                       {"engine_revision": "0" * 40}, {"marker_sha256": "0" * 64}):
            with self.subTest(change=change):
                self.doc = dict(original, **change)
                self.write_record()
                self.check(RECORD_ERROR)
        for key in original:
            with self.subTest(missing=key):
                self.doc = dict(original)
                del self.doc[key]
                self.write_record()
                self.check(RECORD_ERROR)
        raw = json.dumps(original).encode("ascii")
        for malformed in (b"", b"\xff", b"[]", b'{"schema":1,' + raw[1:], raw + b" " * 4096, raw + b"\n{}"):
            self.write_record(malformed)
            self.check(RECORD_ERROR)

    def test_independent_identity_and_policy_pins(self):
        self.prepare("apple")
        self.check(RECORD_ERROR, platform="android")
        self.check(RECORD_ERROR, revision="a" * 40)
        self.check(RECORD_ERROR, record_sha256="a" * 64)
        for field in ("license_sha256", "notices_sha256", "marker_sha256", "header_sha256", "receipt_sha256"):
            with self.subTest(field=field):
                old = self.doc[field]
                self.doc[field] = "a" * 64
                self.write_record()
                self.check(KIT_ERROR)
                self.doc[field] = old
        del self.doc["header_sha256"]
        self.write_record()
        self.check(RECORD_ERROR)

    def test_paths_links_permissions_and_extra_files(self):
        self.prepare("apple")
        alias = self.base / "alias"
        alias.symlink_to(self.base, target_is_directory=True)
        for invalid in (self.record.name, alias / self.record.name,
                        self.base / "out" / ".." / self.record.name):
            self.check(RECORD_ERROR, record=invalid)
        for invalid in (self.kit.name, alias / self.kit.name, self.base / "out" / ".." / self.kit.name):
            self.check(KIT_ERROR, kit=invalid)
        shared = self.base / "shared"
        shared.symlink_to(self.record)
        self.check(RECORD_ERROR, record=shared)
        shared.unlink()
        os.link(self.record, shared)
        self.check(RECORD_ERROR)
        shared.unlink()
        self.kit.chmod(0o755)
        self.check(KIT_ERROR)
        self.kit.chmod(0o700)
        daemon = self.kit / "vortx-streaming-server"
        daemon.chmod(0o644)
        self.check(KIT_ERROR)
        daemon.chmod(0o755)
        self.check()
        extra = self.kit / "extra"
        extra.touch()
        self.check(KIT_ERROR)
        extra.unlink()
        daemon.rename(shared)
        daemon.symlink_to(shared)
        self.check(KIT_ERROR)

    def test_missing_or_repeated_arguments_are_redacted(self):
        self.prepare()
        for key in ("platform", "kit", "record", "record_sha256", "revision"):
            self.check(CLI_ERROR, **{key: None})
            self.check(CLI_ERROR, extra=("--" + key.replace("_", "-"), "untrusted-input"))
        self.check(CLI_ERROR, extra=("--unknown=untrusted-input",))
        self.check(CLI_ERROR, extra=("--help",))
        self.check(KIT_ERROR, kit=self.base / "untrusted-input")

    def test_checkout_and_replacement_during_inspection(self):
        self.prepare()
        args = argparse.Namespace(kit=str(self.kit), platform="android", revision=fixture.REVISION,
                                  record=str(self.record), record_sha256=self.pin)
        with mock.patch.object(verifier, "SCRIPTS", self.base / "scripts"):
            with self.assertRaises(ValueError):
                verifier.compatibility(args)
            with self.assertRaises(ValueError):
                verifier.verify(args, self.doc)
        original = verifier.bundle.inspect

        def replace_after_hashing(*arguments):
            receipt = original(*arguments)
            so = self.kit / "jniLibs/arm64-v8a/libvortx_ffi.so"
            so.rename(self.base / "retired")
            so.write_bytes(b"changed")
            return receipt

        with mock.patch.object(verifier.bundle, "inspect", side_effect=replace_after_hashing):
            with self.assertRaises(ValueError):
                verifier.verify(args, self.doc)


if __name__ == "__main__":
    unittest.main()
