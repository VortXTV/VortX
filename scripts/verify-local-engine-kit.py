#!/usr/bin/env python3
"""Recheck an unpacked contributor kit before each local build. Python 3.9+ on POSIX.

Use python3 -IB scripts/verify-local-engine-kit.py --platform apple|android
--kit ABSOLUTE_DIRECTORY --record ABSOLUTE_JSON --record-sha256 SHA256
--revision ENGINE_REVISION. Supply the last two independently for this app baseline.

The issuer's single-platform JSON record contains schema and recipe (integer 1),
platform, engine_revision, archive_sha256, receipt_sha256, marker_sha256,
license_sha256, notices_sha256 and, for Apple only, header_sha256. Hash the
exact record bytes. Initial unpack must use contributor_bundle.py unpack with
archive_sha256 and the document pins. Subsequent builds need no ZIP. They check
the pinned canonical receipt and every input again. ABI and final link checks
remain the responsibility of the consuming build.
"""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import stat
import sys

SCRIPTS = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS))
import contributor_bundle as bundle


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid local kit arguments.\n")


class Once(argparse.Action):
    def __call__(self, parser, namespace, values, option_string=None):
        if hasattr(namespace, self.dest):
            parser.error("duplicate argument")
        setattr(namespace, self.dest, values)


def absolute(value):
    path = Path(value)
    if path.anchor != "/" or value != str(path) or ".." in path.parts or not path.name:
        raise ValueError
    return path


@contextmanager
def external_directory(path):
    # Reject links before checking for differently cased aliases of the checkout.
    with bundle.directory(path) as folder:
        if any(parent.samefile(SCRIPTS.parent) for parent in (path, *path.parents)):
            raise ValueError
        yield folder


def distinct(pairs):
    doc = dict(pairs)
    if len(doc) != len(pairs):
        raise ValueError
    return doc


def compatibility(args):
    expected = bundle.pin(args.record_sha256, 64)
    revision = bundle.pin(args.revision, 40)
    path = absolute(args.record)
    with external_directory(path.parent) as parent, bundle.regular(parent, path.name) as (stream, size):
        if not 0 < size <= 4096:
            raise ValueError
        raw = stream.read(size + 1)
        if len(raw) != size or hashlib.sha256(raw).hexdigest() != expected:
            raise ValueError
    record = json.loads(raw.decode("utf-8"), object_pairs_hook=distinct)
    pins = {"archive_sha256", "receipt_sha256", "marker_sha256", "license_sha256", "notices_sha256"}
    if args.platform == "apple":
        pins.add("header_sha256")
    if (not isinstance(record, dict) or set(record) != pins | {"schema", "recipe", "platform", "engine_revision"}
            or any(type(record[key]) is not int or record[key] != 1 for key in ("schema", "recipe"))
            or record["platform"] != args.platform or record["engine_revision"] != revision):
        raise ValueError
    for key in pins:
        bundle.pin(record[key], 64)
    return record


def checked_members(folder, names, seen):
    for name, stream, size in bundle.tree_members(folder, names):
        info = os.fstat(stream.fileno())
        if stat.S_IMODE(info.st_mode) != bundle.mode(name):
            raise ValueError
        seen[name] = bundle.identity(info)
        yield name, stream, size


def verify(args, record):
    kit = absolute(args.kit)
    options = argparse.Namespace(command="validate", platform=args.platform, revision=args.revision,
                                 marker_sha256=record["marker_sha256"], license_sha256=record["license_sha256"],
                                 notices_sha256=record["notices_sha256"], header_sha256=record.get("header_sha256"))
    names = bundle.layout(args.platform)
    with external_directory(kit) as folder:
        root = os.fstat(folder)
        if root.st_uid != os.geteuid() or stat.S_IMODE(root.st_mode) != 0o700:
            raise ValueError
        seen = {}
        receipt = bundle.inspect(options, checked_members(folder, names, seen))
        if hashlib.sha256(receipt).hexdigest() != record["receipt_sha256"]:
            raise ValueError
        # Reopen by the path the consumer will use. Detect replacement of an earlier
        # entry while a larger file was being hashed, without reading its data twice.
        with external_directory(kit) as current:
            if bundle.identity(os.fstat(current)) != bundle.identity(root):
                raise ValueError
            for name, stream, _ in bundle.tree_members(current, names):
                if bundle.identity(os.fstat(stream.fileno())) != seen[name]:
                    raise ValueError


def main():
    parser = Parser(add_help=False, allow_abbrev=False, argument_default=argparse.SUPPRESS)
    parser.add_argument("--platform", required=True, action=Once, choices=("apple", "android"))
    for name in ("kit", "record", "record-sha256", "revision"):
        parser.add_argument("--" + name, required=True, action=Once)
    args = parser.parse_args()
    # Keep all supplied data, paths and decoder details out of consuming build logs.
    error = "Compatibility record rejected."
    try:
        record = compatibility(args)
        error = "Local engine kit rejected."
        verify(args, record)
    except Exception:
        print(error, file=sys.stderr)
        return 1
    print("Local engine kit verified.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
