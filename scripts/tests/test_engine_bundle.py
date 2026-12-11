#!/usr/bin/env python3
"""Export list contract: engine-bundle/exports.txt and its parser in scripts/engine_bundle.py.

Standard library only. The module is loaded by path, the way every caller in this repository
uses it, and the CLI is exercised under python3 -I.
"""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "engine_bundle.py"
EXPORTS = ROOT / "engine-bundle" / "exports.txt"
SERVER = ["vortx_server_start", "vortx_server_port", "vortx_server_base_url", "vortx_server_stop"]

SPEC = importlib.util.spec_from_file_location("engine_bundle", SCRIPT)
engine_bundle = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(engine_bundle)


def exports_text(ios_tvos=("vortx_a", "vortx_b", "vortx_server_start"), macos=("vortx_a", "vortx_b")) -> str:
    lines = ["[ios-tvos]", *ios_tvos, "[macos]", *macos]
    return "".join(f"{line}\n" for line in lines)


def run_cli(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        [sys.executable, "-I", str(SCRIPT), *args],
        check=False,
        capture_output=True,
        text=True,
    )


class ExportsTests(unittest.TestCase):
    def committed(self) -> dict:
        return engine_bundle.parse_exports(EXPORTS.read_bytes().decode("utf-8"))

    def assert_rejected(self, text: str, *mentions: str) -> None:
        with self.assertRaises(engine_bundle.ExportsError) as caught:
            engine_bundle.parse_exports(text)
        for mention in mentions:
            self.assertIn(mention, str(caught.exception))

    def test_committed_file_counts(self):
        lists = self.committed()
        self.assertEqual(["ios-tvos", "macos"], list(lists))
        self.assertEqual(24, len(lists["ios-tvos"]))
        self.assertEqual(20, len(lists["macos"]))

    def test_macos_is_ios_tvos_minus_server(self):
        lists = self.committed()
        self.assertEqual(set(SERVER), set(lists["ios-tvos"]) - set(lists["macos"]))
        self.assertEqual(set(), set(lists["macos"]) - set(lists["ios-tvos"]))
        # [macos] is the first 20 names of [ios-tvos] in the same order; the server names close the list.
        self.assertEqual(lists["ios-tvos"][:20], lists["macos"])
        self.assertEqual(SERVER, lists["ios-tvos"][20:])

    def test_rejects_bad_name(self):
        for name in ("vortx_Foo", "foo_bar", "vortx_"):
            with self.subTest(name=name):
                self.assert_rejected(exports_text(ios_tvos=("vortx_a", name)), repr(name))
                self.assert_rejected(exports_text(macos=("vortx_a", name)), repr(name))
        # A name is the whole line: surrounding blanks or a trailing comment are not a function name.
        for line in (" vortx_a", "vortx_a ", "vortx_a\t", "vortx_a # note", "vortx-a"):
            with self.subTest(line=line):
                self.assert_rejected(exports_text(ios_tvos=(line,)), repr(line))

    def test_rejects_duplicate(self):
        self.assert_rejected(exports_text(ios_tvos=("vortx_a", "vortx_b", "vortx_a")), "duplicate", "vortx_a")
        self.assert_rejected(exports_text(macos=("vortx_b", "vortx_b")), "duplicate", "vortx_b")

    def test_rejects_macos_name_not_in_ios_tvos(self):
        self.assert_rejected(exports_text(macos=("vortx_a", "vortx_c")), "vortx_c", "[ios-tvos]")

    def test_rejects_unknown_or_missing_section(self):
        self.assert_rejected(exports_text() + "[android]\nvortx_a\n", "[android]")
        self.assert_rejected("[ios-tvos]\nvortx_a\n", "[macos]")
        self.assert_rejected("[macos]\nvortx_a\n", "[ios-tvos]")
        self.assert_rejected("", "[ios-tvos]")
        self.assert_rejected("vortx_a\n" + exports_text(), "vortx_a", "section")
        self.assert_rejected(exports_text() + "[macos]\nvortx_b\n", "[macos]", "twice")
        self.assert_rejected("[ios-tvos]\nvortx_a\n[macos]\n", "[macos]", "no function")
        self.assert_rejected(" [macos]\n" + exports_text(), "[macos]")

    def test_rejects_crlf(self):
        text = exports_text().replace("\n", "\r\n")
        self.assert_rejected(text, "CRLF")
        self.assert_rejected(exports_text().replace("vortx_b\n", "vortx_b\r", 1), "CRLF")
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "exports.txt"
            path.write_bytes(text.encode("utf-8"))
            result = run_cli("exports", str(path), "--section", "ios-tvos")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn("CRLF", result.stderr)
        self.assertEqual("", result.stdout)

    def test_comments_and_blank_lines_ignored(self):
        text = (
            "# Exported engine functions.\n"
            "\n"
            "[ios-tvos]\n"
            "  # an indented comment\n"
            "vortx_a\n"
            "\n"
            "   \n"
            "vortx_b\n"
            "vortx_server_start\n"
            "[macos]\n"
            "# the macOS slice has no server\n"
            "vortx_a\n"
            "vortx_b\n"
        )
        self.assertEqual(
            {"ios-tvos": ["vortx_a", "vortx_b", "vortx_server_start"], "macos": ["vortx_a", "vortx_b"]},
            engine_bundle.parse_exports(text),
        )

    def test_cli_prints_each_section_in_file_order(self):
        lists = self.committed()
        for section in ("ios-tvos", "macos"):
            with self.subTest(section=section):
                result = run_cli("exports", str(EXPORTS), "--section", section)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual("".join(f"{name}\n" for name in lists[section]), result.stdout)
                self.assertEqual("", result.stderr)

    def test_cli_fails_closed(self):
        with tempfile.TemporaryDirectory() as temp:
            bad = Path(temp) / "exports.txt"
            bad.write_text(exports_text(macos=("vortx_a", "vortx_c")), encoding="utf-8")
            result = run_cli("exports", str(bad), "--section", "ios-tvos")
            self.assertEqual(1, result.returncode, result.stderr)
            self.assertIn("vortx_c", result.stderr)
            self.assertEqual("", result.stdout)

            not_utf8 = Path(temp) / "latin1.txt"
            not_utf8.write_bytes(exports_text().encode("utf-8") + b"# caf\xe9\n")
            result = run_cli("exports", str(not_utf8), "--section", "macos")
            self.assertEqual(1, result.returncode, result.stderr)
            self.assertIn("UTF-8", result.stderr)
            self.assertEqual("", result.stdout)

            result = run_cli("exports", str(Path(temp) / "absent.txt"), "--section", "macos")
            self.assertEqual(1, result.returncode, result.stderr)
            self.assertIn("absent.txt", result.stderr)
            self.assertEqual("", result.stdout)

        result = run_cli("exports", str(EXPORTS), "--section", "android")
        self.assertNotEqual(0, result.returncode)
        self.assertEqual("", result.stdout)


if __name__ == "__main__":
    unittest.main()
