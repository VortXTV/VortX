"""Contract for scripts/generate-engine-notices.py and engine-bundle/about.toml.

The generator turns cargo-about JSON for each engine dependency graph into one
ENGINE-THIRD-PARTY-NOTICES.txt, and merges notices files it rendered earlier. Fixtures are
hand-written cargo-about shaped dicts: no engine source, no network, no cargo.
"""
import copy
import importlib.util
import json
from pathlib import Path
import random
import re
import subprocess
import sys
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/generate-engine-notices.py"
ABOUT_TOML = ROOT / "engine-bundle/about.toml"


def load_generator():
    spec = importlib.util.spec_from_file_location("generate_engine_notices", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


CRATES_IO = "registry+https://github.com/rust-lang/crates.io-index"
# Absolute paths the way cargo-about reports them on a runner and on a Mac.
REGISTRY_DIR = "/Users/builder/.cargo/registry/src/index.crates.io-1949cf8c6b5b557f"
WORKSPACE_DIR = "/home/runner/work/engine/engine-workspace"
# Fictitious private metadata used to check both fields and free text.
MARKER_SPDX = "LicenseRef-Internal-Example"
MARKER_HEADER = "Example-Proprietary: distribution restricted"

MIT_TEXT = "MIT License\n\nCopyright (c) The serde authors\n\nPermission is hereby granted, free of charge.\n"
MIT_TEXT_OTHER = "MIT License\n\nCopyright (c) 2019 Another Author\n\nPermission is hereby granted.\n"
APACHE_TEXT = "Apache License\nVersion 2.0, January 2004\n\nTERMS AND CONDITIONS\n\n\f\nEND OF TERMS\n"
MPL_TEXT = "Mozilla Public License Version 2.0\n==================================\n\n1. Definitions\n"
ISC_TEXT = "ISC License\n\nPermission to use, copy, modify.\n"


def package(name, version, *, source=CRATES_IO, publish=None, repository=None, directory=None, declared=None):
    directory = directory or f"{REGISTRY_DIR}/{name}-{version}"
    if source is None:
        package_id = f"path+file://{directory}#{name}@{version}"
    else:
        package_id = f"{source}#{name}@{version}"
    return {
        "name": name,
        "version": version,
        "id": package_id,
        "license": declared,
        "license_file": None,
        "description": None,
        "source": source,
        "dependencies": [],
        "targets": [],
        "features": {},
        "manifest_path": f"{directory}/Cargo.toml",
        "publish": publish,
        "repository": repository,
        "authors": [],
    }


def graph(*entries):
    """Build cargo-about JSON. Each entry is (package, expression, [(license id, text), ...])."""
    crates = []
    grouped = {}
    for pkg, expression, licenses in entries:
        crates.append({"package": pkg, "license": expression})
        for license_id, text in licenses:
            block = grouped.setdefault((license_id, text), {
                "name": f"{license_id} License",
                "id": license_id,
                "first_of_kind": True,
                "text": text,
                "source_path": f"{pkg['manifest_path'].rsplit('/', 1)[0]}/LICENSE-{license_id}",
                "used_by": [],
            })
            block["used_by"].append({"crate": pkg, "path": pkg["manifest_path"].rsplit("/", 1)[0]})
    licenses = list(grouped.values())
    overview = [{"count": len(block["used_by"]), "name": block["name"], "id": block["id"],
                 "indices": [index], "text": block["text"]} for index, block in enumerate(licenses)]
    return {"overview": overview, "licenses": licenses, "crates": crates}


def serde():
    return (package("serde", "1.0.228", repository="https://github.com/serde-rs/serde"),
            "MIT OR Apache-2.0", [("MIT", MIT_TEXT)])


def anyhow():
    return (package("anyhow", "1.0.98", repository="https://github.com/dtolnay/anyhow"),
            "MIT OR Apache-2.0", [("Apache-2.0", APACHE_TEXT)])


def libc():
    return (package("libc", "0.2.177", repository="https://github.com/rust-lang/libc"),
            "MIT OR Apache-2.0", [("Apache-2.0", APACHE_TEXT)])


def option_ext():
    return (package("option-ext", "0.2.0", repository="https://github.com/soc/option-ext.git"),
            "MPL-2.0", [("MPL-2.0", MPL_TEXT)])


def ring():
    return (package("ring", "0.17.14", repository="https://github.com/briansmith/ring"),
            "Apache-2.0 AND ISC", [("Apache-2.0", APACHE_TEXT), ("ISC", ISC_TEXT)])


# Format 1, verbatim: the rendering of graph(serde(), option_ext()). Every published engine bundle
# carries a notices file in this format and --merge-rendered must keep reading it, so this text is
# never edited to follow a generator change; a change to the format needs a new Format number.
FORMAT_1_GOLDEN = """\
VortX engine third-party notices
Format: vortx-engine-notices 1

The VortX engine is proprietary and is not under the GPL. It is built with the third-party
Rust crates listed below. Each crate keeps its own license; the license texts follow the list.
The engine's own crates are not listed. scripts/generate-engine-notices.py in the VortX
repository writes this file from cargo-about data for each engine dependency graph.

Crates (2)

option-ext 0.2.0
  License: MPL-2.0
  Repository: https://github.com/soc/option-ext.git
  Source: https://crates.io/crates/option-ext/0.2.0

serde 1.0.228
  License: MIT OR Apache-2.0
  Repository: https://github.com/serde-rs/serde

License texts (2)

License 1 of 2: MIT
Used by:
  serde 1.0.228
| MIT License
|
| Copyright (c) The serde authors
|
| Permission is hereby granted, free of charge.

License 2 of 2: MPL-2.0
Used by:
  option-ext 0.2.0
| Mozilla Public License Version 2.0
| ==================================
|
| 1. Definitions

End of VortX engine third-party notices
"""


def crate_headers(text):
    """The crate header lines of the rendered crate list, in order."""
    section = text.split("\nLicense texts", 1)[0].split("\nCrates (", 1)[1].split("\n", 1)[1]
    return re.findall(r"(?m)^([A-Za-z0-9_-]+) (\S+)$", section)


class GenerateEngineNoticesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.gen = load_generator()

    def render(self, *graphs):
        return self.gen.render_notices(list(graphs))

    def assert_fails(self, graphs, *fragments):
        with self.assertRaises(self.gen.NoticesError) as caught:
            self.gen.render_notices(graphs)
        for fragment in fragments:
            self.assertIn(fragment, str(caught.exception))

    def test_dedup_across_graphs(self):
        first = graph(serde(), anyhow())
        second = graph(serde(), libc())
        text = self.render(first, second)
        self.assertEqual(crate_headers(text), [("anyhow", "1.0.98"), ("libc", "0.2.177"), ("serde", "1.0.228")])
        self.assertEqual(text.count("Apache License"), 1, "one Apache-2.0 text for both crates")
        apache_block = text.split("Apache-2.0\nUsed by:\n", 1)[1].split("\n|", 1)[0]
        self.assertEqual(apache_block, "  anyhow 1.0.98\n  libc 0.2.177")
        self.assertEqual(text, self.render(second, first), "graph order must not change the output")
        with self.subTest("one crate version with two different licenses is refused, not merged"):
            changed = (package("serde", "1.0.228", repository="https://github.com/serde-rs/serde"), "MIT",
                       [("MIT", MIT_TEXT)])
            self.assert_fails([first, graph(changed)], "serde 1.0.228")

    def test_sorted_and_deterministic(self):
        entries = [
            (package("zeta", "1.0.0"), "MIT", [("MIT", MIT_TEXT)]),
            (package("alpha", "1.10.0"), "MIT", [("MIT", MIT_TEXT)]),
            (package("alpha", "1.9.0"), "MIT", [("MIT", MIT_TEXT)]),
            (package("alpha", "1.10.0-rc.1"), "MIT", [("MIT", MIT_TEXT)]),
            (package("beta", "0.1.0"), "ISC", [("ISC", ISC_TEXT)]),
            anyhow(),
        ]
        text = self.render(graph(*entries))
        self.assertEqual(crate_headers(text), [
            ("alpha", "1.9.0"), ("alpha", "1.10.0-rc.1"), ("alpha", "1.10.0"), ("anyhow", "1.0.98"),
            ("beta", "0.1.0"), ("zeta", "1.0.0"),
        ])
        license_order = re.findall(r"(?m)^License \d+ of \d+: (.+)$", text)
        self.assertEqual(license_order, ["Apache-2.0", "ISC", "MIT"])
        shuffler = random.Random(301)
        for _ in range(5):
            shuffled = entries[:]
            shuffler.shuffle(shuffled)
            again = graph(*shuffled)
            shuffler.shuffle(again["licenses"])
            for block in again["licenses"]:
                shuffler.shuffle(block["used_by"])
            self.assertEqual(self.render(again), text)
        self.assertTrue(text.endswith("\n") and not text.endswith("\n\n"), "one trailing newline")

    def test_gpl_fails(self):
        cases = {
            "GPL-3.0-or-later": "copyleft-a",
            "LGPL-2.1-only AND MIT": "copyleft-b",
            "MIT OR AGPL-3.0-only": "copyleft-c",
            "GPL-2.0+": "copyleft-d",
            "(MIT OR Apache-2.0) AND lgpl-3.0": "copyleft-e",
            "GPL-2.0-only WITH Classpath-exception-2.0": "copyleft-f",
        }
        for expression, name in cases.items():
            with self.subTest(expression=expression):
                bad = (package(name, "1.0.0"), expression, [("MIT", MIT_TEXT)])
                self.assert_fails([graph(serde(), bad)], name, "GPL")
        with self.subTest("a chosen GPL license text"):
            bad = (package("copyleft-g", "1.0.0"), "MIT", [("GPL-3.0-or-later", "GNU GENERAL PUBLIC LICENSE\n")])
            self.assert_fails([graph(bad)], "GPL-3.0-or-later")
        with self.subTest("the GPL crate in the second graph"):
            bad = (package("copyleft-h", "1.0.0"), "GPL-3.0-only", [("MIT", MIT_TEXT)])
            self.assert_fails([graph(serde()), graph(bad)], "copyleft-h")
        # cargo-about parses crate licenses with spdx's imprecise names on, which match a
        # case-insensitive prefix (gplv3, gpl3, agplv3, "gnu gpl v3") and keep the crate's own
        # spelling in the JSON license field, so those spellings must be refused as well.
        imprecise = {
            "MIT OR GPLv3": "copyleft-i",
            "GPL3": "copyleft-j",
            "AGPLv3": "copyleft-k",
            "LGPLv2.1 OR MIT": "copyleft-l",
            "gnu gpl v3": "copyleft-m",
            "MIT OR gplv2+": "copyleft-n",
        }
        for expression, name in imprecise.items():
            with self.subTest(imprecise=expression):
                bad = (package(name, "1.0.0"), expression, [("MIT", MIT_TEXT)])
                self.assert_fails([graph(serde(), bad)], name, "GPL")
        with self.subTest("an imprecise GPL license text id"):
            bad = (package("copyleft-o", "1.0.0"), "MIT", [("GPLv3", "GNU GENERAL PUBLIC LICENSE\n")])
            self.assert_fails([graph(bad)], "GPLv3")
        # A permissive expression that merely mentions an exception keyword is not GPL.
        fine = (package("rustix", "1.1.2"), "Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT",
                [("MIT", MIT_TEXT_OTHER)])
        self.assertIn("rustix 1.1.2", self.render(graph(fine)))
        # LGPLLR is a separate license for linguistic resources, not a GNU license.
        self.assertFalse(self.gen.is_gpl_family("LGPLLR"))

    def test_mpl_source_pointer_for_option_ext(self):
        text = self.render(graph(serde(), option_ext()))
        self.assertIn(
            "option-ext 0.2.0\n"
            "  License: MPL-2.0\n"
            "  Repository: https://github.com/soc/option-ext.git\n"
            "  Source: https://crates.io/crates/option-ext/0.2.0\n",
            text,
        )
        serde_block = text.split("serde 1.0.228\n", 1)[1].split("\n\n", 1)[0]
        self.assertNotIn("Source:", serde_block, "only MPL crates carry a source pointer")
        self.assertEqual(text.count("Source: "), 1)
        with self.subTest("an MPL crate with no public source cannot be pointed at"):
            local = (package("option-ext", "0.2.0", source=None, directory=f"{WORKSPACE_DIR}/vendor/option-ext",
                             declared="MPL-2.0", repository="https://example.invalid/library"),
                     "MPL-2.0", [("MPL-2.0", MPL_TEXT)])
            self.assert_fails([graph(local)], "option-ext", "crates.io")

    def test_workspace_crates_never_listed(self):
        engine_dir = f"{WORKSPACE_DIR}/crates/engine-core"
        engine = (package("engine-core", "0.1.0", source=None, publish=[], directory=engine_dir),
                  MARKER_SPDX, [(MARKER_SPDX, MARKER_HEADER + "\nAll rights reserved.\n")])
        engine_ffi = (package("engine-ffi", "0.1.0", source=None, publish=[],
                              directory=f"{WORKSPACE_DIR}/crates/engine-ffi"),
                      "MIT", [("MIT", MIT_TEXT)])
        vendored = (package("example-lib", "1.2.3", source=None, repository="https://example.invalid/library",
                            directory=f"{WORKSPACE_DIR}/vendor/example-lib", declared="Apache-2.0"),
                    "Apache-2.0", [("Apache-2.0", APACHE_TEXT)])
        text = self.render(graph(engine, engine_ffi, serde(), vendored))
        self.assertEqual(crate_headers(text), [("example-lib", "1.2.3"), ("serde", "1.0.228")],
                         "a third-party crate built from a local path is still listed")
        for word in ("engine-core", "engine-ffi", MARKER_SPDX, MARKER_HEADER, "All rights reserved"):
            self.assertNotIn(word, text)
        self.assertNotIn("Source:", text)
        mit_block = text.split("MIT\nUsed by:\n", 1)[1].split("\n|", 1)[0]
        self.assertEqual(mit_block, "  serde 1.0.228", "a workspace crate is dropped from used-by lists")
        with self.subTest("an engine crate that is not marked private still never reaches the output"):
            leaked = copy.deepcopy(engine)
            leaked[0]["publish"] = None
            self.assert_fails([graph(leaked, serde())], "leak guard")
        # A GPL crate vendored with publish = false looks like an engine crate. It is refused,
        # never silently dropped.
        vendored_dir = f"{WORKSPACE_DIR}/vendor/copyleft-vendored"
        with self.subTest("a crate shaped like an engine crate under a GPL expression"):
            gpl_private = (package("copyleft-vendored", "2.0.0", source=None, publish=[], directory=vendored_dir),
                           "GPL-3.0-only", [("MIT", MIT_TEXT)])
            self.assert_fails([graph(gpl_private, serde())], "copyleft-vendored", "GPL")
        with self.subTest("a crate shaped like an engine crate with a GPL license text"):
            gpl_text = (package("copyleft-vendored", "2.0.0", source=None, publish=[], directory=vendored_dir),
                        "MIT", [("GPL-3.0-only", "GNU GENERAL PUBLIC LICENSE\n")])
            self.assert_fails([graph(gpl_text, serde())], "copyleft-vendored", "GPL-3.0-only")

    def test_license_texts_included_once(self):
        crlf = APACHE_TEXT.replace("\n", "\r\n")
        trailing = "\n".join(line + "  " for line in APACHE_TEXT.split("\n")) + "\n\n"
        first = graph(anyhow(), (package("itoa", "1.0.15"), "MIT OR Apache-2.0", [("Apache-2.0", crlf)]))
        second = graph(libc(), ring(), (package("ryu", "1.0.20"), "Apache-2.0 OR BSL-1.0", [("Apache-2.0", trailing)]))
        text = self.render(first, second)
        self.assertEqual(text.count("| Apache License"), 1, "identical texts merge, whatever their line endings")
        apache_block = text.split("Apache-2.0\nUsed by:\n", 1)[1].split("\n|", 1)[0]
        self.assertEqual(apache_block, "  anyhow 1.0.98\n  itoa 1.0.15\n  libc 0.2.177\n  ring 0.17.14\n  ryu 1.0.20")
        self.assertIn("| \f\n", text, "a form feed inside a license text is kept as text")
        self.assertNotIn("\r", text)
        different = self.render(graph(serde(), (package("other", "2.0.0"), "MIT", [("MIT", MIT_TEXT_OTHER)])))
        self.assertEqual(len(re.findall(r"(?m)^License \d+ of 2: MIT$", different)), 2,
                         "different texts under one license id stay separate")

    def test_output_has_no_absolute_path(self):
        engine = (package("engine-core", "0.1.0", source=None, publish=[],
                          directory=f"{WORKSPACE_DIR}/crates/engine-core"),
                  "MIT", [("MIT", MIT_TEXT)])
        vendored = (package("example-lib", "1.2.3", source=None, directory=f"{WORKSPACE_DIR}/vendor/example-lib",
                            declared="Apache-2.0", repository="https://example.invalid/library"),
                    "Apache-2.0", [("Apache-2.0", APACHE_TEXT)])
        local_repo = (package("odd", "1.0.0", repository="/Users/builder/src/odd"), "MIT", [("MIT", MIT_TEXT)])
        text = self.render(graph(engine, vendored, serde(), option_ext(), local_repo))
        for fragment in (REGISTRY_DIR, WORKSPACE_DIR, "/Users/", "/home/", "file:", ".cargo", "Cargo.toml"):
            self.assertNotIn(fragment, text)
        self.assertIsNone(re.search(r"(?m)(^|[\s(\"'])/[A-Za-z]", text), "no absolute path anywhere")
        # A path inside a license text is not dropped like a path field, so the output is checked.
        leaks = {
            "runner workspace": "Built from /home/runner/work/engine/LICENSE\n",
            "mac home": "See (/Users/builder/.cargo/registry/src/x/LICENSE)\n",
            "mac temp": "Copied from '/private/var/folders/ab/T/notices'\n",
            "temp": "/tmp/engine/LICENSE\n",
            "mac per-user temp": "Copied from /var/folders/ab/T/notices\n",
            "file url": "Read path+file:///home/runner/work/engine/vendor/x\n",
            "assigned path": "source=/Users/builder/code\n",
            "Windows path": r"Source C:\Users\builder\code",
            "Cargo cache": "See ~/.cargo/registry/src/example/LICENSE\n",
            "without space": "License:/Users/builder/source\n",
            "custom root": "Source=(/mnt/external/build)\n",
            "system root": "Source=/opt/build/LICENSE\n",
            "administrator": "Source=/root/build/LICENSE\n",
            "volume": "Source=/Volumes/build/LICENSE\n",
            "encoded": "Source=%2Fhome%2Fbuilder%2Fsource\n",
            "network share": r"Source \\machine\share\license",
            "markdown": "See \x60/home/build/terms\x60\n",
        }
        for name, leak in leaks.items():
            with self.subTest(name):
                bad = (package("pathy", "1.0.0"), "MIT", [("MIT", "MIT License\n\n" + leak)])
                self.assert_fails([graph(serde(), bad)], "build machine path")
                with self.assertRaises(self.gen.NoticesError):
                    self.gen.merge_rendered([FORMAT_1_GOLDEN.replace("MIT License", "MIT License " + leak.strip())])
        fine = (package("webby", "1.0.0"), "ISC",
                [("ISC", "ISC License\n\nSee https://example.org/home/tmp/license for the file: text.\n")])
        self.assertIn("webby 1.0.0", self.render(graph(fine)), "a web address is not a build machine path")

    def test_credentials_and_query_strings_do_not_enter_notices(self):
        for repo in ("https://user:password@example.invalid/library", "https://example.invalid/?key=secret"):
            with self.subTest(repository=repo):
                item = (package("example", "1.2.3", repository=repo), "MIT", [("MIT", MIT_TEXT)])
                self.assert_fails([graph(item)], "repository")
                body = (package("example", "1.2.3"), "MIT", [("MIT", MIT_TEXT + "See " + repo)])
                self.assert_fails([graph(body)], "address")
                with self.assertRaises(self.gen.NoticesError):
                    self.gen.merge_rendered([FORMAT_1_GOLDEN.replace("https://github.com/serde-rs/serde", repo)])
                with self.assertRaises(self.gen.NoticesError):
                    self.gen.merge_rendered([FORMAT_1_GOLDEN.replace("MIT License", "MIT License " + repo)])

    def test_private_metadata_is_refused_before_render_or_merge(self):
        external = package("example", "1.0.0", source=None, declared="MIT",
                           directory=f"{WORKSPACE_DIR}/vendor/example", repository="https://example.invalid/project")
        external["id"] = external["id"].replace("#example@", "#")
        self.assertIn("example 1.0.0", self.render(graph((external, "MIT", [("MIT", MIT_TEXT)]))))
        for changes in ({"license": MARKER_SPDX}, {"license": MARKER_HEADER}, {"license": "ISC"},
                        {"license": None}, {"source": CRATES_IO}, {"id": CRATES_IO + "#example@1.0.0"},
                        {"id": external["id"].replace("#1.0.0", "#2.0.0")}, {"publish": False},
                        {"publish": "false"}, {"publish": ["restricted"]}, {"repository": None}):
            with self.subTest(changes=changes):
                self.assert_fails([graph(serde(), (external | changes, "MIT", [("MIT", MIT_TEXT)]))])
        for declared in (None, "MIT", MARKER_SPDX):
            for publish in (False, None, "missing"):
                with self.subTest(declared=declared, publish=publish):
                    local = package("my-library", "1.0.0", source=None, publish=publish, declared=declared,
                                    directory=f"{WORKSPACE_DIR}/crates/my-library")
                    if publish == "missing":
                        del local["publish"]
                    self.assert_fails([graph(serde(), (local, "MIT", [("MIT", MIT_TEXT)]))])
        for marker in (MARKER_SPDX, MARKER_HEADER):
            with self.subTest(marker=marker):
                pkg = package("example", "1.0.0", declared=marker)
                self.assert_fails([graph((pkg, "MIT", [("MIT", MIT_TEXT)]))])
                self.assert_fails([graph((package("example", "1.0.0"), "MIT", [("MIT", MIT_TEXT + marker)]))])
                with self.assertRaises(self.gen.NoticesError):
                    self.gen.merge_rendered([FORMAT_1_GOLDEN.replace("MIT License", "MIT License " + marker)])
        relabelled = package("example", "1.0.0", directory=f"{WORKSPACE_DIR}/crates/example")
        self.assert_fails([graph((relabelled, "MIT", [("MIT", MIT_TEXT)]))], "registry")
        for declared in ("ISC", "MPL-2.0"):
            contradictory = package("example", "1.0.0", declared=declared)
            self.assert_fails([graph((contradictory, "MIT", [("MIT", MIT_TEXT)]))], "conflicting")
        dual = package("example", "1.0.0", declared="Apache-2.0/MIT")
        self.assertIn("example 1.0.0", self.render(graph((dual, "Apache-2.0 OR MIT", [("MIT", MIT_TEXT)]))))

    def test_merge_rendered_equals_rendering_both_graphs(self):
        first = graph(serde(), anyhow(), option_ext())
        second = graph(serde(), libc(), ring(), (package("zlib-rs", "0.5.2"), "Zlib", [("Zlib", "zlib License\n")]))
        rendered_first = self.render(first)
        rendered_second = self.render(second)
        both = self.render(first, second)
        self.assertEqual(self.gen.merge_rendered([rendered_first, rendered_second]), both)
        self.assertEqual(self.gen.merge_rendered([rendered_second, rendered_first]), both)
        self.assertEqual(self.gen.merge_rendered([both]), both, "merging one file renders it unchanged")
        self.assertEqual(self.gen.merge_rendered([both, rendered_first]), both)

    def test_merge_rendered_rejects_foreign_text(self):
        rendered = self.render(graph(serde(), anyhow(), option_ext()))
        lines = rendered.split("\n")
        text_line = next(index for index, line in enumerate(lines) if line.startswith("| "))
        foreign = {
            "empty": "",
            "plain text": "These are some notices.\n",
            "markdown notices": (ROOT / "THIRD-PARTY-NOTICES.md").read_text(encoding="utf-8"),
            "truncated": rendered[: len(rendered) // 2],
            "missing footer": rendered.rsplit("End of ", 1)[0],
            "unprefixed text line": "\n".join(lines[:text_line] + [lines[text_line][2:]] + lines[text_line + 1:]),
            "wrong count": rendered.replace("Crates (3)", "Crates (4)", 1),
            "renumbered": rendered.replace("License 2 of 3:", "License 3 of 3:", 1),
            "unknown crate field": rendered.replace("  License: MPL-2.0\n", "  License: MPL-2.0\n  Note: x\n", 1),
            "invalid version": rendered.replace("0.2.0", "latest"),
            "gpl crate": rendered.replace("  License: MIT OR Apache-2.0\n", "  License: GPL-3.0-only\n", 1),
            "imprecise gpl crate": rendered.replace("  License: MIT OR Apache-2.0\n", "  License: MIT OR GPLv3\n", 1),
            "build machine path": rendered.replace("| 1. Definitions\n", "| 1. Definitions /home/runner/x\n", 1),
            "duplicate user": rendered.replace("  serde 1.0.228\n", "  serde 1.0.228\n  serde 1.0.228\n"),
            "mislabelled grant": rendered.replace("  License: MIT OR Apache-2.0\n", "  License: ISC\n"),
            "missing coverage": rendered.replace("  serde 1.0.228\n", "  anyhow 1.0.98\n"),
        }
        for name, text in foreign.items():
            with self.subTest(name):
                self.assertNotEqual(text, rendered)
                with self.assertRaises(self.gen.NoticesError):
                    self.gen.merge_rendered([text])
                with self.assertRaises(self.gen.NoticesError):
                    self.gen.merge_rendered([rendered, text])

    def test_format_1_is_frozen(self):
        """The header, the intro prose and the footer are part of format 1, not free wording.

        --merge-rendered reads every header line byte for byte, so a wording edit made after a
        bundle is published would stop that bundle's notices from merging. Such an edit needs a new
        Format number and a parser that still reads format 1.
        """
        golden_lines = FORMAT_1_GOLDEN.split("\n")
        self.assertEqual(self.gen.HEADER, tuple(golden_lines[:len(self.gen.HEADER)]))
        self.assertEqual(golden_lines[len(self.gen.HEADER)], "Crates (2)", "the header ends where the crates begin")
        self.assertEqual(self.gen.FOOTER, golden_lines[-2])
        self.assertEqual(golden_lines[-1], "")
        self.assertEqual(self.render(graph(serde(), option_ext())), FORMAT_1_GOLDEN)
        self.assertEqual(self.gen.merge_rendered([FORMAT_1_GOLDEN]), FORMAT_1_GOLDEN)
        self.assertEqual(self.gen.merge_rendered([FORMAT_1_GOLDEN, self.render(graph(libc()))]),
                         self.render(graph(serde(), option_ext(), libc())))

    def test_crate_without_license_text_or_expression_fails(self):
        for expression in ("Unknown", "", "NOASSERTION"):
            with self.subTest(expression=expression):
                bad = (package("mystery", "1.0.0"), expression, [("MIT", MIT_TEXT)])
                self.assert_fails([graph(serde(), bad)], "mystery")
        with self.subTest("a listed crate that no license text covers"):
            bare = graph(serde())
            bare["crates"].append({"package": package("textless", "1.0.0"), "license": "MIT"})
            self.assert_fails([bare], "textless")
        with self.subTest("a license text used by a crate the graph does not list"):
            orphan = graph(serde())
            orphan["licenses"][0]["used_by"].append({"crate": package("ghost", "1.0.0"), "path": None})
            self.assert_fails([orphan], "ghost")
        with self.subTest("not cargo-about JSON"):
            self.assert_fails([{"crates": "none"}], "crates")
        with self.subTest("no third-party crate at all"):
            self.assert_fails([graph()], "no third-party crate")

    def test_graphs_must_be_complete_individually(self):
        valid = graph(serde())
        no_text = graph(serde())
        no_text["licenses"].clear()
        self.assert_fails([valid, no_text], "serde", "no license text")
        no_crate = graph(anyhow())
        no_crate["licenses"].extend(valid["licenses"])
        self.assert_fails([valid, no_crate], "serde")
        self.assert_fails([valid, graph()], "no third-party crate")
        orphan = graph(anyhow())
        orphan["licenses"][0]["used_by"].clear()
        self.assert_fails([valid, orphan], "used_by")

    def test_metadata_cannot_hide_a_different_package_or_gpl_option(self):
        bad_version = (package("example", "latest"), "MIT", [("MIT", MIT_TEXT)])
        self.assert_fails([graph(bad_version)], "version")
        tampered = graph(serde())
        tampered["crates"][0]["package"]["license"] = "MIT OR LGPL-2.1-only"
        self.assert_fails([tampered], "serde", "GPL")
        other_source = graph(serde())
        other_source["licenses"][0]["used_by"][0]["crate"] = package("serde", "1.0.228", source=None)
        self.assert_fails([other_source], "serde")
        ambiguous = graph(serde(), (package("other", "1.0.0", source=None, publish=[]), "MIT", [("MIT", MIT_TEXT)]))
        del ambiguous["crates"][1]["package"]["source"]
        self.assert_fails([ambiguous], "source")
        duplicate = graph(serde(), serde())
        self.assert_fails([duplicate], "serde")

    def test_selected_grants_must_satisfy_the_expression(self):
        for expression, license_id in (
            ("MIT", "ISC"), ("MIT AND ISC", "MIT"), ("(MIT OR Apache-2.0) AND ISC", "MIT"),
            ("MIT OR", "MIT"), ("(MIT", "MIT"), ("MIT WITH GPL-3.0", "MIT"),
            ("MIT OR Unlicense", "Unlicense"), ("LicenseRef-unknown", "LicenseRef-unknown"),
            ("Apache-2.0 WITH LLVM-exception", "Apache-2.0"),
        ):
            with self.subTest(expression=expression, license_id=license_id):
                bad = (package("mismatch", "1.0.0"), expression, [(license_id, MIT_TEXT)])
                self.assert_fails([graph(bad)], "mismatch")
        for expression in ("Apache-2.0/MIT", "Unlicense OR MIT", "ISC AND Apache-2.0 OR MIT"):
            with self.subTest(expression=expression):
                good = (package("choice", "1.0.0"), expression, [("MIT", MIT_TEXT)])
                self.assertIn("choice 1.0.0", self.render(graph(good)))
        both = (package("both", "1.0.0"), "(MIT OR Apache-2.0) AND ISC",
                [("MIT", MIT_TEXT), ("ISC", ISC_TEXT)])
        self.assertIn("both 1.0.0", self.render(graph(both)))

    def test_wrongly_labelled_gpl_text_is_rejected(self):
        for qualifier in ("", "Lesser ", "Library ", "Affero "):
            with self.subTest(qualifier=qualifier):
                body = f"  GNU {qualifier}General Public License\nVersion 3\n"
                self.assert_fails([graph((package("bad", "1.0.0"), "MIT", [("MIT", body)]))], "GPL")
        for body in ("\ufeffGNU GENERAL PUBLIC LICENSE\nVersion 3", "GNU GENERAL PUBLIC LICENSE Version 3"):
            self.assert_fails([graph((package("bad", "1.0.0"), "MIT", [("MIT", body)]))], "GPL")
        private = (package("local", "1.0.0", source=None, publish=[]), "MIT",
                   [("MIT", "GNU GENERAL PUBLIC LICENSE\n")])
        self.assert_fails([graph(private, serde())], "GPL")

    def test_about_toml_shape(self):
        text = ABOUT_TOML.read_text(encoding="utf-8")
        config = tomllib.loads(text)
        accepted = config.get("accepted")
        self.assertIsInstance(accepted, list)
        self.assertEqual(len(accepted), len(set(accepted)))
        self.assertEqual(set(accepted), self.gen.ACCEPTED)
        self.assertEqual(len(accepted), 8)
        for required in ("MIT", "Apache-2.0", "MPL-2.0", "ISC", "Zlib", "BSD-3-Clause", "Unicode-3.0",
                         "CDLA-Permissive-2.0"):
            self.assertIn(required, accepted)
        self.assertEqual([entry for entry in accepted if self.gen.is_gpl_family(entry)], [])
        self.assertEqual(config.get("private"), {"ignore": True})
        self.assertIs(config.get("ignore-build-dependencies"), True)
        self.assertIs(config.get("ignore-dev-dependencies"), True)
        self.assertNotIn("targets", config, "the workflow appends targets per graph")
        self.assertIsNone(re.search(r"(?m)^\s*\[[^\]\"]*\]\s*$", text), "no table header")
        appended = tomllib.loads(text.rstrip("\n") + '\ntargets = ["aarch64-apple-ios", "aarch64-linux-android"]\n')
        self.assertEqual(appended["targets"], ["aarch64-apple-ios", "aarch64-linux-android"])

    def test_cli_renders_merges_and_fails_closed(self):
        with tempfile.TemporaryDirectory() as scratch:
            scratch = Path(scratch)
            first, second, bad = scratch / "apple.json", scratch / "android.json", scratch / "bad.json"
            first.write_text(json.dumps(graph(serde(), option_ext())), encoding="utf-8")
            second.write_text(json.dumps(graph(libc(), serde())), encoding="utf-8")
            bad.write_text(json.dumps(graph((package("copyleft", "1.0.0"), "GPL-3.0-only", [("MIT", MIT_TEXT)]))),
                           encoding="utf-8")

            def run(*args):
                result = subprocess.run([sys.executable, "-I", str(SCRIPT), *args], capture_output=True, text=True)
                self.assertNotIn(str(scratch), result.stderr + result.stdout)
                self.assertNotIn("secret-example", result.stderr + result.stdout)
                return result

            result = run("--about-json", str(first), str(second), "--out", str(scratch / "both.txt"))
            self.assertEqual(result.returncode, 0, result.stderr)
            expected = self.render(json.loads(first.read_text()), json.loads(second.read_text()))
            self.assertEqual((scratch / "both.txt").read_text(encoding="utf-8"), expected)

            for name, path in (("apple.txt", first), ("android.txt", second)):
                self.assertEqual(run("--about-json", str(path), "--out", str(scratch / name)).returncode, 0)
            result = run("--merge-rendered", str(scratch / "apple.txt"), str(scratch / "android.txt"),
                         "--out", str(scratch / "merged.txt"))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((scratch / "merged.txt").read_text(encoding="utf-8"), expected)

            fallback = graph(serde())
            fallback["licenses"][0]["source_path"] = None
            fallback_path = scratch / "fallback.json"
            fallback_path.write_text(json.dumps(fallback), encoding="utf-8")
            result = run("--about-json", str(fallback_path), "--out", str(scratch / "fallback.txt"))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("lack a source path", result.stderr)
            self.assertIn("missing attribution", result.stderr)
            self.assertIn("Verify attribution and coverage", result.stdout)
            self.assertEqual((scratch / "fallback.txt").read_text(encoding="utf-8"), self.render(fallback))

            result = run("--about-json", str(first), str(bad), "--out", str(scratch / "gpl.txt"))
            self.assertEqual(result.returncode, 1)
            self.assertIn("copyleft", result.stderr)
            self.assertFalse((scratch / "gpl.txt").exists(), "a failed run writes nothing")

            (scratch / "foreign.txt").write_text("not notices\n", encoding="utf-8")
            (scratch / "keep.txt").write_text("previous\n", encoding="utf-8")
            result = run("--merge-rendered", str(scratch / "foreign.txt"), "--out", str(scratch / "keep.txt"))
            self.assertEqual(result.returncode, 1)
            self.assertEqual((scratch / "keep.txt").read_text(encoding="utf-8"), "previous\n",
                             "a failed run leaves an existing output untouched")

            result = run("--about-json", str(scratch / "missing.json"), "--out", str(scratch / "x.txt"))
            self.assertEqual(result.returncode, 1)
            self.assertEqual(run("--out", str(scratch / "y.txt")).returncode, 2, "one mode is required")

            good = first.read_text(encoding="utf-8")
            for broken in ('{"crates":[],' + good[1:], '{"x":NaN,' + good[1:]):
                bad.write_text(broken, encoding="utf-8")
                self.assertEqual(run("--about-json", str(bad), "--out", str(scratch / "keep.txt")).returncode, 1)
                self.assertEqual((scratch / "keep.txt").read_text(encoding="utf-8"), "previous\n")
            self.assertEqual(run("--about-json", str(first), "--out", str(first)).returncode, 1)
            self.assertEqual(first.read_text(encoding="utf-8"), good)
            bad.write_text(json.dumps(graph((package("secret-example", "1.0.0"), "MIT", []))), encoding="utf-8")
            self.assertEqual(run("--about-json", str(bad), "--out", str(scratch / "out.txt")).returncode, 1)
            self.assertEqual(run("--about-json", str(bad), "--out", "x", "--secret-example").returncode, 2)


if __name__ == "__main__":
    unittest.main()
