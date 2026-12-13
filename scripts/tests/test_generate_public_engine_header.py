#!/usr/bin/env python3
"""Exercise the public C interface using only synthetic declarations and app sources."""
from __future__ import annotations

import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/generate-public-engine-header.py"
CHECK = ROOT / "scripts/check-public-engine-header.sh"
FIXTURE = ROOT / "scripts/tests/fixtures/synthetic_private_engine.h"
SAMPLE = FIXTURE.read_text(encoding="utf-8")
NAMES = ["vortx_open", "vortx_check", "vortx_close"]

SPEC = importlib.util.spec_from_file_location("generator", SCRIPT)
generator = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(generator)
generate = generator.generate_public_header


class HeaderTests(unittest.TestCase):
    def setUp(self):
        self.header = generate(SAMPLE, NAMES)

    def test_only_listed_prototypes_in_order(self):
        self.assertEqual(NAMES, re.findall(r"\bvortx_\w+", self.header))
        self.assertIn("int32_t (*)(void *, const char *)", self.header)
        self.assertTrue(self.header.startswith("#ifndef VORTX_FFI_PUBLIC_H\n#define VORTX_FFI_PUBLIC_H\n"))
        self.assertIn('extern "C" {', self.header)

    def test_no_comments(self):
        for fragment in ("//", "/*", "*/", "/sample/", "hidden.c", "drop me", "SAMPLE_ENGINE_H"):
            self.assertNotIn(fragment, self.header)
        self.assertNotRegex(self.header, r"(?m)^[^#].*\)\s*\{")

    def test_needed_typedefs_kept_unused_dropped(self):
        self.assertIn("typedef struct SampleHandle SampleHandle;", self.header)
        self.assertLess(self.header.index("(*SampleVerify)"), self.header.index("typedef SampleVerify SampleCallback;"))
        self.assertNotIn("UnusedHandle", self.header)
        close = generate(SAMPLE, ["vortx_close"])
        self.assertNotIn("SampleVerify", close)
        self.assertNotIn("SampleCallback", close)

    def test_parameter_and_callback_names_are_not_types(self):
        sample = """
            typedef struct HiddenTag Hint;
            typedef int (*Check)(int Hint, void *confidential);
            void vortx_check(int Hint, Check verify, void (*another)(void (*callback)(int Hint)));
        """
        header = generate(sample, ["vortx_check"])
        self.assertIn("typedef int (*Check)(int, void *);", header)
        self.assertIn("void vortx_check(int, Check, void (*)(void (*)(int)));", header)
        for unused in ("HiddenTag", "Hint", "confidential", "verify", "another", "callback"):
            self.assertNotIn(unused, header)

    def test_struct_tag_is_not_an_alias_reference(self):
        # The tag and typedef namespaces are separate. Only the second declaration is needed.
        sample = "typedef struct HiddenTag Alias; typedef struct Alias Handle; void vortx_check(Handle *x);"
        header = generate(sample, ["vortx_check"])
        self.assertIn("typedef struct Alias Handle;", header)
        self.assertNotIn("HiddenTag", header)
        with self.assertRaises(ValueError):
            generate("typedef struct HiddenTag Alias; void vortx_check(struct Alias *x);", ["vortx_check"])

    def test_only_supported_header_wrappers_and_system_includes_are_accepted(self):
        for source in (
            "#if 0\nvoid vortx_check(int key);\n#endif",
            "#include <stdint.h>\n#define uint32_t uint64_t\nvoid vortx_check(uint32_t key);",
            '#include "/sample/secret.h"\nvoid vortx_check(int key);',
            "#ifndef H\n#define H\n#else\nvoid vortx_check(int key);\n#endif",
            "#ifndef H\n#define H\nvoid vortx_check(H *h);\n#endif",
            "#ifndef VORTX_FFI_PUBLIC_H\n#define VORTX_FFI_PUBLIC_H\nvoid vortx_check(int key);\n#endif",
            "void vortx_check(UnknownType value);",
        ):
            with self.subTest(source=source), self.assertRaises(ValueError):
                generate(source, ["vortx_check"])

    def test_unsupported_type_specifiers_cannot_be_discarded_as_names(self):
        for keyword in ("long", "short", "unsigned", "signed", "const", "volatile", "_Atomic", "restrict"):
            for parameter in (f"int {keyword}", f"void (*cb)(int {keyword})"):
                with self.subTest(parameter=parameter), self.assertRaises(ValueError):
                    generate(f"void vortx_check({parameter});", ["vortx_check"])

    def test_includes_minimal(self):
        self.assertEqual({"stdint.h", "stdbool.h"}, set(re.findall(r"#include <([^>]+)>", self.header)))
        self.assertNotIn("#include", generate(SAMPLE, ["vortx_close"]))
        sizes = generate("size_t vortx_size(void);", ["vortx_size"])
        self.assertEqual(["stddef.h"], re.findall(r"#include <([^>]+)>", sizes))

    def test_missing_name_fails(self):
        with self.assertRaisesRegex(ValueError, "missing from private header: vortx_missing"):
            generate(SAMPLE, NAMES + ["vortx_missing"])

    def test_deterministic(self):
        self.assertEqual(self.header, generate(SAMPLE, NAMES))
        self.assertEqual(self.header, generate(SAMPLE.replace("drop me", "change me"), NAMES))

    def test_refuses_ambiguous_or_unsafe_declarations(self):
        for declaration in (
            "int vortx_close(void);",
            'const char *vortx_data(void) __attribute__((section("/sample/build")));',
            "void vortx_data(void) { return; }",
            "void vortx_data(int n), vortx_other(void);",
            "void vortx_data(void); /* unfinished",
        ):
            with self.subTest(declaration=declaration), self.assertRaises(ValueError):
                source = SAMPLE.replace("// void vortx_missing(void);", declaration)
                generate(source, NAMES + ([] if "vortx_close" in declaration else ["vortx_data"]))
        with self.assertRaises(ValueError):
            generate(SAMPLE, NAMES + NAMES)

    def test_matches_public_compilation_stub_and_excludes_indirect_lookups(self):
        script = (ROOT / "scripts/build-stub-engine-xcframeworks.sh").read_text(encoding="utf-8")
        _, tail = script.split('cat > "$ENGINE_STUB_SRC/vortx/vortx_ffi.h" <<\'EOF\'\n')
        stub = tail.split("\nEOF\n", 1)[0]
        names = generator.engine_bundle.read_exports(ROOT / "engine-bundle/exports.txt")["ios-tvos"]
        self.assertEqual(24, len(names))
        header = generate(stub, names)
        self.assertEqual(names, re.findall(r"\bvortx_\w+", header))
        self.assertNotIn("CI", header)
        self.assertNotIn(".swift", header)
        control = (ROOT / "app/SourcesShared/ProtectedNzbControl.swift").read_text(encoding="utf-8")
        dynamic = set(re.findall(r'dlsym\(\w+,\s*"(vortx_\w+)"\)', control))
        self.assertTrue(dynamic - {"vortx_string_free"})
        self.assertEqual({"vortx_string_free"}, dynamic.intersection(names))
        crash = (ROOT / "app/SourcesShared/VortXCrashReporter.swift").read_text(encoding="utf-8")
        local = set(re.findall(r"\b(vortx_\w+)\s*\(", crash))
        self.assertTrue(local)
        self.assertTrue(local.isdisjoint(names))


class CommandTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        directory = Path(scratch.name)
        self.exports = directory / "exports.txt"
        self.exports.write_text("[ios-tvos]\n" + "\n".join(NAMES) + "\n[macos]\nvortx_open\n", encoding="utf-8")
        self.public = directory / "generated header.h"

    def run_generator(self, out):
        return subprocess.run([sys.executable, "-IB", str(SCRIPT), "--private", str(FIXTURE),
                               "--exports", str(self.exports), "--out", str(out)], capture_output=True, text=True)

    def test_cli_uses_the_entire_public_surface(self):
        result = self.run_generator(self.public)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual("", result.stdout)
        self.assertEqual(generate(SAMPLE, NAMES).encode(), self.public.read_bytes())

    def test_missing_export_writes_no_partial_file(self):
        self.exports.write_text("[ios-tvos]\nvortx_missing\n[macos]\nvortx_missing\n", encoding="utf-8")
        result = self.run_generator(self.public)
        self.assertEqual(1, result.returncode)
        self.assertIn("missing from private header: vortx_missing", result.stderr)
        self.assertNotIn("/sample/", result.stderr)
        self.assertFalse(self.public.exists())

    def test_refuses_to_overwrite_input(self):
        before = self.exports.read_bytes()
        result = self.run_generator(self.exports)
        self.assertEqual(1, result.returncode)
        self.assertEqual(before, self.exports.read_bytes())

    def test_check_rejects_extra_material_even_when_all_prototypes_match(self):
        command = [sys.executable, "-IB", str(SCRIPT), "--private", str(FIXTURE),
                   "--exports", str(self.exports), "--check", str(self.public)]
        self.assertEqual(0, self.run_generator(self.public).returncode)
        self.assertEqual(0, subprocess.run(command, capture_output=True).returncode)
        original = self.public.read_bytes()
        for extra in (b"// /sample/build/hidden.c\n", b"void vortx_unlisted(void);\n"):
            self.public.write_bytes(original + extra)
            result = subprocess.run(command, capture_output=True)
            self.assertEqual(1, result.returncode)
            self.assertNotIn(extra, result.stderr)
            self.assertEqual(original + extra, self.public.read_bytes())

    def check(self, header):
        if not shutil.which("xcrun"):
            if os.environ.get("VORTX_REQUIRE_APPLE_FIXTURES") == "1":
                self.fail("Apple fixtures require xcrun")
            self.skipTest("xcrun is unavailable")
        self.public.write_text(header, encoding="utf-8")
        return subprocess.run(["bash", str(CHECK), str(FIXTURE), str(self.public), str(self.exports)],
                              capture_output=True, text=True)

    def test_equivalence_passes_generated_header(self):
        result = self.check(generate(SAMPLE, NAMES))
        self.assertEqual(0, result.returncode, result.stderr)

    def test_equivalence_fails_changed_parameter_type(self):
        original = generate(SAMPLE, NAMES)
        altered = original.replace("uint64_t", "uint32_t")
        self.assertNotEqual(original, altered)
        result = self.check(altered)
        self.assertNotEqual(0, result.returncode)
        self.assertIn("incompatible", result.stderr)

    def test_equivalence_fails_missing_public_declaration(self):
        result = self.check(generate(SAMPLE, NAMES[:-1]))
        self.assertNotEqual(0, result.returncode)
        self.assertIn("vortx_close", result.stderr)


if __name__ == "__main__":
    unittest.main()
