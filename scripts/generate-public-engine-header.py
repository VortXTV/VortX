#!/usr/bin/env python3
"""Project a C header onto the listed Apple functions and their required types."""
from __future__ import annotations

import argparse
import importlib.util
import re
import sys
from pathlib import Path

SPEC = importlib.util.spec_from_file_location("engine_bundle", Path(__file__).with_name("engine_bundle.py"))
engine_bundle = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(engine_bundle)

IDENT = r"[A-Za-z_][A-Za-z_0-9]*"
INTEGER = re.compile(r"u?int(?:8|16|32|64|ptr|max)_t")
SIZES = {"size_t", "ptrdiff_t", "wchar_t", "max_align_t"}
PRIMITIVES = {"void", "char", "int", "bool", "float", "double"} | SIZES
RESERVED = set("""
    auto break case char const continue default do double else enum extern float for goto if
    inline int long register restrict return short signed sizeof static struct switch typedef
    union unsigned void volatile while _Alignas _Alignof _Atomic _Bool _Complex _Generic
    _Imaginary _Noreturn _Static_assert _Thread_local bool true false
""".split())


def _body(source: str) -> str:
    """Remove only comments, a header guard, standard includes and C++ linkage wrappers."""
    if "\\\n" in source or "\r" in source:
        raise ValueError("unsupported line continuation")
    text = re.sub(r"/\*.*?\*/|//[^\n]*", " ", source, flags=re.S)
    lines = [line.strip() for line in text.split("\n") if line.strip()]
    if lines[:1] == ["#pragma once"]:
        lines = lines[1:]
    guard = re.fullmatch(r"#ifndef ([A-Z_][A-Z_0-9]*)", lines[0]) if lines else None
    if guard and lines[1:2] == ["#define " + guard[1]] and lines[-1:] == ["#endif"]:
        lines = lines[2:-1]
        if guard[1] == "VORTX_FFI_PUBLIC_H" or guard[1] in re.findall(IDENT, " ".join(lines)):
            raise ValueError("header guard reused in input declarations")
    while lines and re.fullmatch(r"#include <(?:stdint|stdbool|stddef)\.h>", lines[0]):
        lines.pop(0)
    if (lines[:3] == ["#ifdef __cplusplus", 'extern "C" {', "#endif"]
            and lines[-3:] == ["#ifdef __cplusplus", "}", "#endif"]):
        lines = lines[3:-3]
    body = " ".join(lines)
    if re.search(r"[^a-zA-Z0-9_ *,();\t]", body):
        raise ValueError("unsupported directive or declaration in input header")
    return body


class _Declarations:
    """Parse a narrow C subset. Only type positions create dependencies."""

    def __init__(self, source: str):
        self.tokens = re.findall(rf"{IDENT}|[^\s]", _body(source))
        self.tokens.reverse()
        self.types: dict[str, str] = {}
        self.functions: dict[str, str] = {}
        self.dependencies: dict[str, set[str]] = {}
        while self.tokens:
            self.references: set[str] = set()
            alias = self.take("typedef")
            if alias and self.take("struct"):
                tag = self.identifier()
                name = self.identifier()
                text = f"struct {tag} {name}"
            else:
                kind = self.type_name()
                if alias and self.take("("):
                    self.require("*")
                    name = self.identifier()
                    self.require(")")
                    text = f"{kind} (*{name}){self.parameters()}"
                else:
                    name = self.identifier()
                    text = kind + ("" if kind.endswith("*") else " ") + name
                    if not alias:
                        text += self.parameters()
            self.require(";")
            if name in self.dependencies or name in PRIMITIVES or INTEGER.fullmatch(name):
                raise ValueError("duplicate or reserved declaration in input header")
            self.dependencies[name] = self.references
            if alias:
                self.types[name] = "typedef " + text + ";"
            else:
                self.functions[name] = text + ";"

    def take(self, token: str) -> bool:
        if self.tokens and self.tokens[-1] == token:
            self.tokens.pop()
            return True
        return False

    def require(self, token: str) -> None:
        if not self.take(token):
            raise ValueError("unsupported or malformed declaration")

    def identifier(self, *, type_position=False) -> str:
        if not self.tokens or not re.fullmatch(IDENT, self.tokens[-1]):
            raise ValueError("expected an identifier")
        name = self.tokens.pop()
        if not type_position and (name in RESERVED or name.startswith("__")):
            raise ValueError("reserved identifier in declaration")
        return name

    def type_name(self) -> str:
        qualifier = "const " if self.take("const") else ""
        name = self.identifier(type_position=True)
        if name not in self.types and name not in PRIMITIVES and not INTEGER.fullmatch(name):
            raise ValueError("unsupported parameter or return type")
        self.references.add(name)
        return qualifier + name + (" *" if self.take("*") else "")

    def parameters(self, depth: int = 0) -> str:
        if depth > 8:
            raise ValueError("too many nested callbacks")
        self.require("(")
        parameters = []
        while True:
            kind = self.type_name()
            callback = self.take("(")
            if callback:
                self.require("*")
            # Parameter names carry no C type information and can shadow an unrelated typedef.
            if self.tokens and re.fullmatch(IDENT, self.tokens[-1]):
                self.identifier()
            if callback:
                self.require(")")
                kind += " (*)" + self.parameters(depth + 1)
            parameters.append(kind)
            if not self.take(","):
                break
        self.require(")")
        return "(" + ", ".join(parameters) + ")"


def generate_public_header(private_text: str, names: list[str]) -> str:
    if not names or len(names) != len(set(names)) or not all(engine_bundle.NAME_PATTERN.fullmatch(n) for n in names):
        raise ValueError("invalid export names")
    parsed = _Declarations(private_text)
    for name in names:
        if name not in parsed.functions:
            raise ValueError(f"missing from private header: {name}")

    declarations = [parsed.functions[name] for name in names]
    words = set().union(*(parsed.dependencies[name] for name in names))
    needed = set()
    while pending := (parsed.types.keys() & words) - needed:
        for name in pending:
            words.update(parsed.dependencies[name])
        needed.update(pending)
    typedefs = [line for name, line in parsed.types.items() if name in needed]
    if re.findall(r"\bvortx_\w+", "\n".join(typedefs + declarations)) != names:
        raise ValueError("unexpected engine identifiers in public declarations")

    lines = ["#ifndef VORTX_FFI_PUBLIC_H", "#define VORTX_FFI_PUBLIC_H", ""]
    if any(INTEGER.fullmatch(word) for word in words):
        lines.append("#include <stdint.h>")
    if "bool" in words:
        lines.append("#include <stdbool.h>")
    if words & SIZES:
        lines.append("#include <stddef.h>")
    lines += ["", "#ifdef __cplusplus", 'extern "C" {', "#endif", ""]
    if typedefs:
        lines += typedefs + [""]
    lines += declarations + ["", "#ifdef __cplusplus", "}", "#endif", "#endif", ""]
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--private", required=True, type=Path)
    parser.add_argument("--exports", required=True, type=Path)
    output = parser.add_mutually_exclusive_group(required=True)
    output.add_argument("--out", type=Path)
    output.add_argument("--check", type=Path, help="compare the exact generated bytes with an existing header")
    args = parser.parse_args()
    try:
        names = engine_bundle.read_exports(args.exports)["ios-tvos"]
        data = generate_public_header(args.private.read_text(encoding="utf-8"), names).encode("ascii")
        if args.check:
            if args.check.read_bytes() != data:
                raise ValueError("public header differs from the expected declarations")
        else:
            # A fresh output prevents input aliases or symlinks from replacing either source.
            with args.out.open("xb") as stream:
                stream.write(data)
    except (OSError, UnicodeError):
        print("Unable to read the input files or create a fresh output header.", file=sys.stderr)
        return 1
    except ValueError as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
