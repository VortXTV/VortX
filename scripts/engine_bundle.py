#!/usr/bin/env python3
"""Engine bundle tooling: the exported engine function list, engine-bundle/exports.txt.

One self-contained standard-library script. It imports nothing from the repository, so it is
safe to run as `python3 -I scripts/engine_bundle.py ...`; callers that need its functions load
it by path with importlib.

The export list names the engine C functions the app calls, in two sections: `[ios-tvos]` for
the iOS and tvOS slices and `[macos]` for the macOS slice, which has no in-process server. Each
name is `vortx_` followed by lowercase letters, digits or underscores, alone on its line. Lines
whose first non-blank character is `#` and blank lines are skipped. Line endings must be LF.

    python3 -I scripts/engine_bundle.py exports FILE --section {ios-tvos,macos}

prints one section, one name per line, in file order, and exits 1 with the reason on stderr when
the file is malformed.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

SECTIONS = ("ios-tvos", "macos")
NAME_PATTERN = re.compile(r"vortx_[a-z0-9_]+", re.ASCII)
SECTION_PATTERN = re.compile(r"\[([^\[\]]*)\]")


class ExportsError(ValueError):
    """The export list is malformed."""


def _check_line_endings(text: str) -> None:
    if "\r" in text:
        line = text.count("\n", 0, text.index("\r")) + 1
        raise ExportsError(f"line {line}: CRLF or a bare carriage return; the export list uses LF line endings")


def parse_exports(text: str) -> dict[str, list[str]]:
    """Return {"ios-tvos": [...], "macos": [...]} in file order, or raise ExportsError."""
    _check_line_endings(text)
    lists: dict[str, list[str]] = {}
    current = None
    for number, line in enumerate(text.split("\n"), start=1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        header = SECTION_PATTERN.fullmatch(line)
        if header:
            section = header.group(1)
            if section not in SECTIONS:
                raise ExportsError(f"line {number}: unknown section [{section}]; expected [ios-tvos] or [macos]")
            if section in lists:
                raise ExportsError(f"line {number}: section [{section}] appears twice")
            lists[section] = []
            current = section
            continue
        if current is None:
            raise ExportsError(f"line {number}: {line!r} comes before the first section header")
        if not NAME_PATTERN.fullmatch(line):
            raise ExportsError(
                f"line {number}: invalid function name {line!r}; "
                "expected vortx_ followed by lowercase letters, digits or underscores"
            )
        if line in lists[current]:
            raise ExportsError(f"line {number}: duplicate function {line} in [{current}]")
        lists[current].append(line)
    for section in SECTIONS:
        if section not in lists:
            raise ExportsError(f"missing section [{section}]")
        if not lists[section]:
            raise ExportsError(f"section [{section}] lists no function")
    known = set(lists["ios-tvos"])
    unknown = [name for name in lists["macos"] if name not in known]
    if unknown:
        raise ExportsError("[macos] lists functions missing from [ios-tvos]: " + ", ".join(unknown))
    return {section: lists[section] for section in SECTIONS}


def read_exports(path: Path) -> dict[str, list[str]]:
    """Parse an export list file; the raw bytes are decoded so a CRLF file is never normalized."""
    try:
        data = path.read_bytes()
    except OSError as error:
        raise ExportsError(f"{path}: cannot read: {error.strerror or error}") from None
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as error:
        raise ExportsError(f"{path}: not UTF-8 text (byte offset {error.start})") from None
    try:
        return parse_exports(text)
    except ExportsError as error:
        raise ExportsError(f"{path}: {error}") from None


def command_exports(args: argparse.Namespace) -> int:
    names = read_exports(Path(args.file))[args.section]
    sys.stdout.write("".join(f"{name}\n" for name in names))
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="engine_bundle.py", description="Engine bundle tooling.")
    commands = parser.add_subparsers(dest="command", metavar="COMMAND")
    commands.required = True
    exports = commands.add_parser(
        "exports",
        help="print one section of an export list, one name per line, in file order",
    )
    exports.add_argument("file", metavar="FILE")
    exports.add_argument("--section", required=True, choices=SECTIONS)
    exports.set_defaults(handler=command_exports)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return args.handler(args)
    except ExportsError as error:
        print(f"engine_bundle.py {args.command}: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
