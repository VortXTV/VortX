#!/usr/bin/env python3
"""Render the VortX engine's third-party notices (ENGINE-THIRD-PARTY-NOTICES.txt).

  generate-engine-notices.py --about-json FILE... --out FILE
      Render one notices file from cargo-about JSON (`cargo about generate --format json`, run with
      engine-bundle/about.toml), one FILE per engine dependency graph. Supply checked local inputs
      from the exact build. This tool cannot establish which packages were built or verify the text
      against upstream sources.
  generate-engine-notices.py --merge-rendered FILE... --out FILE
      Merge notices files this tool rendered earlier (the Apple and Android bundles each carry one).
      The result equals rendering every graph behind them at once. Pass only files taken from bundle
      archives whose sha256 matches the manifest: the parser checks the format, not the provenance.

Rules, all fail closed (exit 1 and nothing written):
  * no crate may name a GPL, LGPL or AGPL license anywhere in its expression, and no license text
    may be one: the engine contains no GPL code. Imprecise spellings that cargo-about accepts
    (GPLv3, gpl3, AGPLv3, "gnu gpl v3") count too;
  * the engine's own crates (path packages marked publish = false) are never listed, and one of
    them that names a GPL family license is refused rather than skipped, since a GPL crate vendored
    with publish = false would look exactly like that;
  * every MPL crate gets a source pointer to its exact crates.io release, so one that is not from
    crates.io stops the run;
  * each input independently needs an approved set of texts satisfying every listed crate;
  * refuse private licensing metadata, local paths and credential-bearing URLs. Command-line
    diagnostics never include supplied paths, package names or other untrusted text.
Crates are deduplicated across graphs and sorted by name, then version; identical license texts
appear once. Exit 0 written, 1 refused, 2 usage error. Python standard library only.
"""
from __future__ import annotations

import argparse
from collections.abc import Iterable, Sequence
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import unicodedata
from urllib.parse import unquote

# Format 1. --merge-rendered reads these lines byte for byte, and the notices file in every
# published engine bundle carries them, so the intro prose is part of the format, not free wording.
# Any change to TITLE, FORMAT_LINE, INTRO, FOOTER or the crate and license text layout needs a new
# Format number, and the parser must keep accepting format 1 files. test_format_1_is_frozen in
# scripts/tests/test_generate_engine_notices.py pins the format 1 text.
TITLE = "VortX engine third-party notices"
FORMAT_LINE = "Format: vortx-engine-notices 1"
INTRO = (
    "The VortX engine is proprietary and is not under the GPL. It is built with the third-party",
    "Rust crates listed below. Each crate keeps its own license; the license texts follow the list.",
    "The engine's own crates are not listed. scripts/generate-engine-notices.py in the VortX",
    "repository writes this file from cargo-about data for each engine dependency graph.",
)
HEADER = (TITLE, FORMAT_LINE, "", *INTRO, "")
FOOTER = "End of VortX engine third-party notices"

CRATES_IO_SOURCES = frozenset({
    "registry+https://github.com/rust-lang/crates.io-index",
    "sparse+https://index.crates.io/",
})
# Generic privacy constraints apply to both package metadata and the complete rendered file.
PRIVATE_RE = re.compile(r"LicenseRef-|proprietary\s*:|\bclosed[\s-]+source\b", re.IGNORECASE)

NAME_RE = re.compile(r"[A-Za-z0-9_-]+")
VERSION_RE = re.compile(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}"
                        r"(?:-[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)?(?:\+[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)?")
URL_RE = re.compile(r"https?://[A-Za-z0-9.-]+(?::[0-9]+)?(?:/[\w./+~-]*)?")
# Selected grants must match engine-bundle/about.toml. Additional alternatives may occur only
# on branches of an expression that are not selected.
ACCEPTED = frozenset({"MIT", "Apache-2.0", "BSD-3-Clause", "CDLA-Permissive-2.0", "ISC",
                      "MPL-2.0", "Unicode-3.0", "Zlib"})
ALTERNATIVES = frozenset({"0BSD", "BSD-1-Clause", "BSD-2-Clause", "BSL-1.0", "CC0-1.0",
                          "MIT-0", "Unlicense"})
# cargo-about parses crate licenses with spdx's imprecise names on: a case-insensitive prefix match
# (gplv3, gpl3, agplv3, "gnu gpl v3", lgpl) whose original spelling stays in the JSON license field.
# So any id that starts with GPL, LGPL or AGPL counts, except LGPLLR, a separate license for
# linguistic resources.
GPL_FAMILY_RE = re.compile(r"(?:A|L)?GPL(?!LR$)", re.IGNORECASE)
GPL_HEADER_RE = re.compile(r"^[ \t\ufeff]*GNU (?:AFFERO |LESSER |LIBRARY )?GENERAL PUBLIC LICENSE"
                           r"(?:[ \t,]+V(?:ERSION)?[ \t]*\d+(?:\.\d+)*)?[ \t]*\r?$",
                           re.IGNORECASE | re.MULTILINE)
BUILD_PATH_RE = re.compile(r"(?<![\w.])(?:\.{1,2}|~[\w.-]*)?[\\/]{1,2}(?=[\w.~+-])"
                           r"|(?:\b[a-z]:|file:|\.cargo[\\/](?:registry|git))[\\/]", re.IGNORECASE)
UNSAFE_URL_RE = re.compile(r"\b[a-z][a-z0-9+.-]*://[^\s/?#]*@|[?&][^\s=&#?]+=", re.IGNORECASE)
MPL_FAMILY_RE = re.compile(r"MPL-", re.IGNORECASE)
LICENSE_TOKEN_RE = re.compile(r"[A-Za-z0-9.+:-]+")
OPERATORS = frozenset({"AND", "OR", "WITH"})
NO_EXPRESSION = frozenset({"", "UNKNOWN", "NOASSERTION", "NONE"})

CRATES_HEADING_RE = re.compile(r"Crates \((\d+)\)")
TEXTS_HEADING_RE = re.compile(r"License texts \((\d+)\)")
CRATE_LINE_RE = re.compile(r"([A-Za-z0-9_-]+) ([0-9A-Za-z.+-]+)")
USED_BY_LINE_RE = re.compile(r"  ([A-Za-z0-9_-]+) ([0-9A-Za-z.+-]+)")

CrateKey = tuple[str, str]
TextKey = tuple[str, str]


class NoticesError(ValueError):
    """The notices cannot be written truthfully; the message says why."""


class CopyleftError(NoticesError):
    """A prohibited GPL family license was found."""


@dataclass(frozen=True)
class Crate:
    name: str
    version: str
    license: str
    repository: str | None
    source: str | None

    @property
    def key(self) -> CrateKey:
        return (self.name, self.version)


def license_ids(expression: str) -> list[str]:
    """The license ids an SPDX expression names, without operators or WITH exceptions."""
    tokens = LICENSE_TOKEN_RE.findall(expression)
    ids = []
    skip_next = False
    for token in tokens:
        if skip_next:
            skip_next = False
        elif token.upper() == "WITH":
            skip_next = True
        elif token.upper() not in OPERATORS:
            ids.append(token)
    return ids


def is_gpl_family(license_id: str) -> bool:
    return GPL_FAMILY_RE.match(license_id.strip()) is not None


def _satisfies(expression: str, selected: set[str]) -> bool:
    """Check the supported SPDX subset. Consume both sides even when one OR arm suffices."""
    if not selected <= ACCEPTED:
        return False
    tokens = expression.replace("/", " OR ").replace("(", " ( ").replace(")", " ) ").split()
    if len(tokens) > 256:
        return False
    stream = iter(tokens)
    current = next(stream, None)
    seen = set()

    def take(expected: str) -> bool:
        nonlocal current
        if current != expected:
            return False
        current = next(stream, None)
        return True

    def term() -> bool:
        if take("("):
            result = disjunction()
            if not take(")"):
                raise ValueError
            return result
        grant = current
        if grant not in ACCEPTED and grant not in ALTERNATIVES:
            raise ValueError
        take(grant)
        if take("WITH"):
            # An Apache text by itself does not document an additional exception.
            if grant != "Apache-2.0" or not take("LLVM-exception"):
                raise ValueError
            return False
        seen.add(grant)
        return grant in selected

    def conjunction() -> bool:
        result = term()
        while take("AND"):
            result &= term()
        return result

    def disjunction() -> bool:
        result = conjunction()
        while take("OR"):
            result |= conjunction()
        return result

    try:
        return disjunction() and current is None and selected <= seen
    except ValueError:
        return False


def normalize_text(text: str) -> str:
    """One canonical form per license text: LF line ends, no trailing blanks, no edge blank lines."""
    lines = [line.rstrip(" \t") for line in text.replace("\r\n", "\n").replace("\r", "\n").split("\n")]
    start = next((index for index, line in enumerate(lines) if line), len(lines))
    end = next((index for index in range(len(lines), 0, -1) if lines[index - 1]), 0)
    return "\n".join(lines[start:end])


def one_line(value: str) -> str:
    return " ".join(value.split())


def _identifier_key(text: str) -> tuple[tuple[int, int, str], ...]:
    return tuple((0, int(part), "") if part.isascii() and part.isdigit() else (1, 0, part)
                 for part in text.split("."))


def version_key(version: str) -> tuple:
    core = version.partition("+")[0]
    release, dash, pre = core.partition("-")
    return (_identifier_key(release), 0 if dash else 1, _identifier_key(pre) if dash else (), version)


def crate_sort_key(key: CrateKey) -> tuple:
    name, version = key
    return (name.lower(), name, version_key(version))


def _is_first_party(package: dict) -> bool:
    """Treat only explicit unpublished local packages as private. Fail on uncertain origin."""
    name, version = _package_key(package, "metadata")
    source = package.get("source")
    identifier = package.get("id")
    if "source" not in package or not isinstance(identifier, str):
        raise NoticesError(f"crate {name} has no source or package id")
    origin, _, suffix = identifier.rpartition("#")
    declared = package.get("license")
    if isinstance(declared, str) and any(map(is_gpl_family, LICENSE_TOKEN_RE.findall(declared))):
        raise CopyleftError(f"crate {name} declares a GPL family license")
    if source is None:
        manifest = package.get("manifest_path")
        if ("publish" not in package or not isinstance(manifest, str) or not manifest.startswith("/")
                or not manifest.endswith("/Cargo.toml") or any(p in (".", "..") for p in manifest.split("/"))
                or unquote(origin) != "path+file://" + manifest.removesuffix("/Cargo.toml")
                or suffix not in (version, f"{name}@{version}")):
            raise NoticesError(f"crate {name} has incomplete or inconsistent path metadata")
        if package["publish"] == []:
            return True
        # The checked graph must establish a third-party import. A missing publish field,
        # a permissive license string or the name of a directory is insufficient alone.
        if (package["publish"] is not None or not manifest.endswith(f"/vendor/{name}/Cargo.toml")
                or not isinstance(declared, str) or not declared.strip() or not _repository(package)):
            raise NoticesError(f"leak guard: crate {name} lacks third-party provenance")
    elif (not isinstance(source, str) or source not in CRATES_IO_SOURCES or origin != source
          or suffix != f"{name}@{version}"):
        raise NoticesError(f"crate {name} has an inconsistent registry source")
    else:
        manifest = package.get("manifest_path")
        if (not isinstance(manifest, str) or not manifest.endswith(f"/{name}-{version}/Cargo.toml")
                or "/registry/src/" not in manifest or any(p in (".", "..") for p in manifest.split("/"))):
            raise NoticesError(f"crate {name} lacks a matching registry manifest")
    if declared is not None and (not isinstance(declared, str) or PRIVATE_RE.search(declared)):
        raise NoticesError(f"leak guard: crate {name} has private licensing metadata")
    return False


def _package_key(package: object, where: str) -> CrateKey:
    if not isinstance(package, dict):
        raise NoticesError(f"{where}: a crate entry has no package object")
    name, version = package.get("name"), package.get("version")
    if not isinstance(name, str) or not NAME_RE.fullmatch(name):
        raise NoticesError(f"{where}: crate name {name!r} is not a cargo package name")
    if not isinstance(version, str) or not VERSION_RE.fullmatch(version):
        raise NoticesError(f"{where}: crate {name} has version {version!r}, which is not a cargo version")
    return (name, version)


def _repository(package: dict) -> str | None:
    value = package.get("repository")
    if isinstance(value, str) and URL_RE.fullmatch(value.strip()):
        return value.strip()
    if isinstance(value, str) and value.strip().lower().startswith(("https:", "http:")):
        raise NoticesError("unsafe repository address")
    return None


def _crates_io_pointer(name: str, version: str) -> str:
    return f"https://crates.io/crates/{name}/{version}"


def _add_crate(crates: dict[CrateKey, Crate], crate: Crate, where: str) -> None:
    known = crates.get(crate.key)
    if known is not None and known != crate:
        raise NoticesError(f"{where}: crate {crate.name} {crate.version} appears twice with different "
                           f"details ({known.license!r} vs {crate.license!r})")
    crates[crate.key] = crate


def _first_party_gpl(where: str, package: dict, named: str) -> NoticesError:
    return CopyleftError(f"{where}: crate {package.get('name')} {package.get('version')} looks like an engine "
                        f"crate (a path package with publish = false) but names {named}, a GPL family "
                        f"license; the engine must contain no GPL, LGPL or AGPL code, and a vendored "
                        f"third-party crate must not be marked publish = false")


def _graph_crate(entry: object, where: str) -> Crate | None:
    if not isinstance(entry, dict):
        raise NoticesError(f"{where}: a crates entry is not an object")
    package = entry.get("package")
    if isinstance(package, dict) and _is_first_party(package):
        expression = entry.get("license")
        if isinstance(expression, str) and any(map(is_gpl_family, LICENSE_TOKEN_RE.findall(expression))):
            raise _first_party_gpl(where, package, one_line(expression))
        return None
    name, version = _package_key(package, where)
    expression = entry.get("license")
    if not isinstance(expression, str) or one_line(expression).upper() in NO_EXPRESSION:
        raise NoticesError(f"{where}: crate {name} {version} has no license expression cargo-about could "
                           f"determine ({expression!r}); add a clarification to engine-bundle/about.toml")
    expression = one_line(expression)
    if package.get("license") is not None and one_line(package["license"].replace("/", " OR ")) != one_line(
            expression.replace("/", " OR ")):
        raise NoticesError(f"{where}: crate {name} has conflicting license metadata")
    source = None
    if any(MPL_FAMILY_RE.match(license_id) for license_id in license_ids(expression)):
        if package.get("source") not in CRATES_IO_SOURCES:
            raise NoticesError(f"{where}: crate {name} {version} is under {expression} but was not built "
                               f"from crates.io, so no public source pointer can be written for it")
        source = _crates_io_pointer(name, version)
    return Crate(name, version, expression, _repository(package), source)


def _graph_text(block: object, where: str, packages: dict[CrateKey, dict]) -> tuple[TextKey, set[CrateKey]] | None:
    if not isinstance(block, dict):
        raise NoticesError(f"{where}: a licenses entry is not an object")
    license_id, text, used_by = block.get("id"), block.get("text"), block.get("used_by")
    if not isinstance(license_id, str) or not one_line(license_id):
        raise NoticesError(f"{where}: a license text has no id")
    if not isinstance(text, str) or not isinstance(used_by, list) or not used_by:
        raise NoticesError(f"{where}: license {license_id} has no text or no used_by list")
    users = set()
    for use in used_by:
        package = use.get("crate") if isinstance(use, dict) else None
        if isinstance(package, dict) and _is_first_party(package):
            if is_gpl_family(license_id) or GPL_HEADER_RE.search(text):
                raise _first_party_gpl(where, package, one_line(license_id))
            continue
        key = _package_key(package, where)
        listed = packages.get(key)
        if listed != package:
            raise NoticesError(f"{where}: license {license_id} names an unlisted package {key[0]} {key[1]}")
        users.add(key)
    if not users:
        return None
    normalized = normalize_text(text)
    if not normalized:
        raise NoticesError(f"{where}: license {license_id} has an empty text")
    return (one_line(license_id), normalized), users


def _collect_graph(graph: object, where: str, crates: dict[CrateKey, Crate],
                   texts: dict[TextKey, set[CrateKey]]) -> None:
    if not isinstance(graph, dict) or not isinstance(graph.get("crates"), list) \
            or not isinstance(graph.get("licenses"), list):
        raise NoticesError(f"{where}: not cargo-about JSON (it needs crates and licenses lists)")
    packages = {}
    for entry in graph["crates"]:
        crate = _graph_crate(entry, where)
        if crate is not None:
            if crate.key in packages:
                raise NoticesError(f"{where}: duplicate package {crate.name} {crate.version}")
            packages[crate.key] = entry["package"]
            _add_crate(crates, crate, where)
    for block in graph["licenses"]:
        found = _graph_text(block, where, packages)
        if found is not None:
            key, users = found
            texts.setdefault(key, set()).update(users)


def _validate(crates: dict[CrateKey, Crate], texts: dict[TextKey, set[CrateKey]]) -> None:
    if not crates:
        raise NoticesError("no third-party crate to list; refusing to write empty notices")
    for crate in crates.values():
        if PRIVATE_RE.search(crate.license):
            raise NoticesError(f"leak guard: crate {crate.name} has a private license expression")
        if any(is_gpl_family(token) for token in LICENSE_TOKEN_RE.findall(crate.license)):
            raise CopyleftError(f"crate {crate.name} {crate.version} is under {crate.license}, which names a "
                               f"GPL family license; the engine must contain no GPL, LGPL or AGPL code")
        is_mpl = any(MPL_FAMILY_RE.match(license_id) for license_id in license_ids(crate.license))
        if is_mpl and crate.source != _crates_io_pointer(crate.name, crate.version):
            raise NoticesError(f"crate {crate.name} {crate.version} is under {crate.license} and needs the "
                               f"source pointer {_crates_io_pointer(crate.name, crate.version)}")
        if not is_mpl and crate.source is not None:
            raise NoticesError(f"crate {crate.name} {crate.version} has an unexpected source pointer")
    covered: dict[CrateKey, set[str]] = {}
    for (license_id, text), users in texts.items():
        if is_gpl_family(license_id) or GPL_HEADER_RE.search(text):
            names = ", ".join(f"{name} {version}" for name, version in sorted(users, key=crate_sort_key))
            raise CopyleftError(f"license text {license_id} (used by {names}) is a GPL family license; "
                               f"the engine must contain no GPL, LGPL or AGPL code")
        for name, version in sorted(users - crates.keys(), key=crate_sort_key):
            raise NoticesError(f"license text {license_id} is used by crate {name} {version}, "
                               f"which no graph lists")
        for key in users:
            covered.setdefault(key, set()).add(license_id)
    for key, crate in crates.items():
        if key not in covered:
            raise NoticesError(f"crate {crate.name} {crate.version} has no license text")
        if not _satisfies(crate.license, covered[key]):
            raise NoticesError(f"crate {crate.name} {crate.version} lacks a valid, approved license selection")


def _render(crates: dict[CrateKey, Crate], texts: dict[TextKey, set[CrateKey]]) -> str:
    _validate(crates, texts)
    ordered_crates = [crates[key] for key in sorted(crates, key=crate_sort_key)]
    ordered_texts = sorted(texts.items(), key=lambda item: (item[0][0].lower(), item[0][0], item[0][1]))
    lines = [*HEADER, f"Crates ({len(ordered_crates)})", ""]
    for crate in ordered_crates:
        lines.append(f"{crate.name} {crate.version}")
        lines.append(f"  License: {crate.license}")
        if crate.repository:
            lines.append(f"  Repository: {crate.repository}")
        if crate.source:
            lines.append(f"  Source: {crate.source}")
        lines.append("")
    lines += [f"License texts ({len(ordered_texts)})", ""]
    for number, ((license_id, text), users) in enumerate(ordered_texts, start=1):
        lines.append(f"License {number} of {len(ordered_texts)}: {license_id}")
        lines.append("Used by:")
        lines.extend(f"  {name} {version}" for name, version in sorted(users, key=crate_sort_key))
        lines.extend(f"| {line}" if line else "|" for line in text.split("\n"))
        lines.append("")
    lines.append(FOOTER)
    output = "\n".join(lines) + "\n"
    if re.search(r"[\x00-\x08\x0b\x0e-\x1f\x7f\ud800-\udfff]", output):
        raise NoticesError("the notices contain invalid text characters")
    # Inspect decoded text without rewriting any attribution. Exclude web addresses only
    # from filesystem-path detection, after checking the entire text for credentials.
    inspected = unicodedata.normalize("NFKC", unquote(output))
    if PRIVATE_RE.search(inspected):
        raise NoticesError("leak guard: the notices contain private licensing metadata")
    if UNSAFE_URL_RE.search(inspected):
        raise NoticesError("the notices contain an unsafe web address")
    if BUILD_PATH_RE.search(URL_RE.sub("", inspected)):
        raise NoticesError("the notices contain a build machine path")
    return output


def render_notices(graphs: Sequence[dict], labels: Sequence[str] | None = None) -> str:
    """Render one notices text from cargo-about JSON objects, one per dependency graph."""
    crates: dict[CrateKey, Crate] = {}
    texts: dict[TextKey, set[CrateKey]] = {}
    for index, graph in enumerate(graphs):
        where = labels[index] if labels else f"graph {index + 1}"
        own, own_texts = {}, {}
        _collect_graph(graph, where, own, own_texts)
        _validate(own, own_texts)
        for crate in own.values():
            _add_crate(crates, crate, where)
        for key, users in own_texts.items():
            texts.setdefault(key, set()).update(users)
    return _render(crates, texts)


class _Lines:
    """A strict reader over a rendered notices file."""

    def __init__(self, text: str, where: str) -> None:
        if not text.endswith("\n"):
            raise NoticesError(f"{where}: not a rendered engine notices file (no final newline)")
        self.lines = text[:-1].split("\n")
        self.index = 0
        self.where = where

    def fail(self, message: str) -> NoticesError:
        return NoticesError(f"{self.where}: line {self.index + 1}: {message}; not a notices file this tool rendered")

    def peek(self) -> str | None:
        return self.lines[self.index] if self.index < len(self.lines) else None

    def take(self) -> str:
        line = self.peek()
        if line is None:
            raise self.fail("the file ends early")
        self.index += 1
        return line

    def expect(self, wanted: str) -> None:
        if self.take() != wanted:
            self.index -= 1
            raise self.fail(f"expected {wanted!r}")

    def match(self, pattern: re.Pattern, what: str) -> re.Match:
        found = pattern.fullmatch(self.take())
        if found is None:
            self.index -= 1
            raise self.fail(f"expected {what}")
        return found

    def optional_field(self, label: str) -> str | None:
        line = self.peek()
        prefix = f"  {label}: "
        if line is None or not line.startswith(prefix):
            return None
        self.index += 1
        return line[len(prefix):]


def _parse_crate(reader: _Lines, header: re.Match) -> Crate:
    name, version = header.group(1), header.group(2)
    if not VERSION_RE.fullmatch(version):
        raise reader.fail("expected a cargo package version")
    expression = reader.optional_field("License")
    if not expression or one_line(expression) != expression:
        raise reader.fail(f"crate {name} {version} needs one License line")
    repository = reader.optional_field("Repository")
    if repository is not None and not URL_RE.fullmatch(repository):
        raise reader.fail(f"crate {name} {version} has a repository that is not a web address")
    source = reader.optional_field("Source")
    if source is not None and source != _crates_io_pointer(name, version):
        raise reader.fail(f"crate {name} {version} has a source pointer this tool does not write")
    reader.expect("")
    return Crate(name, version, expression, repository, source)


def _parse_text_block(reader: _Lines, number: int, total: int) -> tuple[TextKey, set[CrateKey]]:
    heading = reader.match(re.compile(rf"License {number} of {total}: (\S.*)"), f"license text {number} of {total}")
    license_id = heading.group(1)
    if one_line(license_id) != license_id:
        raise reader.fail("a license id spans more than one word gap")
    reader.expect("Used by:")
    users: set[CrateKey] = set()
    while (line := reader.peek()) is not None and line.startswith("  "):
        used = reader.match(USED_BY_LINE_RE, "a used-by crate")
        users.add((used.group(1), used.group(2)))
    if not users:
        raise reader.fail(f"license text {number} lists no crate")
    body = []
    while (line := reader.peek()) is not None and line.startswith("|"):
        if line != "|" and not line.startswith("| "):
            raise reader.fail("a license text line must start with '| '")
        body.append(reader.take()[2:])
    text = "\n".join(body)
    if not text or normalize_text(text) != text:
        raise reader.fail(f"license text {number} is empty or not in canonical form")
    reader.expect("")
    return (license_id, text), users


def _parse_rendered(text: str, where: str, crates: dict[CrateKey, Crate],
                    texts: dict[TextKey, set[CrateKey]]) -> None:
    reader = _Lines(text, where)
    for line in HEADER:
        reader.expect(line)
    crate_total = int(reader.match(CRATES_HEADING_RE, "the crate count").group(1))
    reader.expect("")
    own: dict[CrateKey, Crate] = {}
    while not TEXTS_HEADING_RE.fullmatch(reader.peek() or ""):
        crate = _parse_crate(reader, reader.match(CRATE_LINE_RE, "a crate line or the license texts heading"))
        if crate.key in own:
            raise reader.fail(f"crate {crate.name} {crate.version} is listed twice")
        own[crate.key] = crate
    if len(own) != crate_total:
        raise reader.fail(f"the file promises {crate_total} crates and lists {len(own)}")
    text_total = int(reader.match(TEXTS_HEADING_RE, "the license text count").group(1))
    reader.expect("")
    own_texts: dict[TextKey, set[CrateKey]] = {}
    for number in range(1, text_total + 1):
        key, users = _parse_text_block(reader, number, text_total)
        if key in own_texts:
            raise reader.fail(f"license text {number} repeats an earlier text")
        own_texts[key] = users
    reader.expect(FOOTER)
    if reader.peek() is not None:
        raise reader.fail("text follows the end line")
    if _render(own, own_texts) != text:
        raise reader.fail("the notices are not in canonical order or contain duplicates")
    for crate in own.values():
        _add_crate(crates, crate, where)
    for key, users in own_texts.items():
        texts.setdefault(key, set()).update(users)


def merge_rendered(texts: Sequence[str], labels: Sequence[str] | None = None) -> str:
    """Merge notices texts this tool rendered; equals rendering all of their graphs at once.

    The parser checks the format and the license rules, not where a file came from: a hand-edited
    file in canonical form merges. So the inputs must be the notices files taken from engine bundle
    archives whose sha256 matches the bundle manifest, never a loose copy.
    """
    crates: dict[CrateKey, Crate] = {}
    merged: dict[TextKey, set[CrateKey]] = {}
    for index, text in enumerate(texts):
        where = labels[index] if labels else f"notices file {index + 1}"
        if not isinstance(text, str):
            raise NoticesError(f"{where}: not text")
        _parse_rendered(text, where, crates, merged)
    return _render(crates, merged)


def _read(path: Path) -> str:
    try:
        return path.read_bytes().decode("utf-8")
    except OSError as error:
        raise NoticesError(f"cannot read {path}: {error.strerror or error}") from None
    except UnicodeDecodeError:
        raise NoticesError(f"{path}: not UTF-8 text") from None


def _read_json(path: Path) -> object:
    def require_unique(pairs):
        obj = dict(pairs)
        if len(obj) != len(pairs):
            raise NoticesError(f"{path}: duplicate JSON key")
        return obj

    def reject_constant(value):
        raise NoticesError(f"{path}: non-finite JSON number {value}")

    try:
        return json.loads(_read(path), object_pairs_hook=require_unique, parse_constant=reject_constant)
    except json.JSONDecodeError as error:
        raise NoticesError(f"{path}: not JSON ({error.msg} at line {error.lineno})") from None


def _write_atomically(path: Path, text: str) -> None:
    directory = path.parent if str(path.parent) else Path(".")
    handle = None
    try:
        handle = tempfile.NamedTemporaryFile(dir=directory, prefix=".engine-notices-", delete=False)
        with handle:
            handle.write(text.encode("utf-8"))
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(handle.name, 0o644)
        os.replace(handle.name, path)
    except OSError as error:
        if handle is not None and os.path.exists(handle.name):
            os.unlink(handle.name)
        raise NoticesError(f"cannot write {path}: {error.strerror or error}") from None


def _summary(text: str) -> str:
    crates = CRATES_HEADING_RE.search(text)
    licenses = TEXTS_HEADING_RE.search(text)
    return f"{crates.group(1)} crates, {licenses.group(1)} license texts" if crates and licenses else ""


class _Arguments(argparse.ArgumentParser):
    def error(self, message: str) -> None:
        self.print_usage(sys.stderr)
        self.exit(2, "generate-engine-notices: invalid arguments\n")


def main(argv: Iterable[str] | None = None) -> int:
    parser = _Arguments(
        prog="generate-engine-notices.py",
        description="Render or merge the VortX engine third-party notices.",
    )
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--about-json", nargs="+", type=Path, metavar="FILE",
                      help="cargo-about JSON, one file per engine dependency graph")
    mode.add_argument("--merge-rendered", nargs="+", type=Path, metavar="FILE",
                      help="notices files this tool rendered earlier, from bundle archives the manifest verifies")
    parser.add_argument("--out", required=True, type=Path, metavar="FILE", help="the notices file to write")
    args = parser.parse_args(None if argv is None else list(argv))
    try:
        for path in args.about_json or args.merge_rendered:
            if not path.is_file():
                raise NoticesError(f"{path}: a local input file is required")
            if args.out.exists() and path.samefile(args.out):
                raise NoticesError("the notices output must be separate from every input")
        if args.about_json:
            graphs = [_read_json(path) for path in args.about_json]
            output = render_notices(graphs)
            missing = sum(not block.get("source_path") for graph in graphs for block in graph["licenses"])
            if missing:
                print(f"generate-engine-notices: {missing} license text blocks lack a source path. "
                      "Check for generic fallback texts and missing attribution.", file=sys.stderr)
        else:
            output = merge_rendered([_read(path) for path in args.merge_rendered])
        _write_atomically(args.out, output)
    except CopyleftError:
        print("generate-engine-notices: refused a prohibited copyleft license.", file=sys.stderr)
        return 1
    except (ValueError, OSError, RecursionError):
        print("generate-engine-notices: refused. Check input files, approved licenses, source metadata "
              "and output access.", file=sys.stderr)
        return 1
    print(f"generate-engine-notices: wrote notices ({_summary(output)}). "
          "Verify attribution and coverage against the exact build before packaging.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
