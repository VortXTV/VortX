#!/usr/bin/env bash
#
# The ONE definition of "this commit carries proprietary VortX engine source".
#
# Shared deliberately by both guard layers so they can never drift apart:
#   .githooks/pre-push                        (local, blocks the push)
#   .github/workflows/engine-leak-guard.yml   (remote, alarms on what got through)
#
# WHY THIS EXISTS
# A rule kept only in documentation fails the first time someone has not read it. The rule
# lives here instead, so both guard layers fire for anyone, whether or not they know it.
#
# THE RULE IS CONTENT, NOT NAMES
# Nothing below looks at a branch or tag name, because a name says nothing about content.
# Every probe reads the actual tree of the actual commit being pushed.
#
# USAGE
#   scan-proprietary-engine.sh paths <commit-ish>...   # probe those commits
#   scan-proprietary-engine.sh paths -                 # commit-ish list on stdin
#   scan-proprietary-engine.sh markers <commit-ish>    # content-marker sweep of one tree
#   scan-proprietary-engine.sh artifacts <commit-ish>... # native binaries those commits add
#   scan-proprietary-engine.sh artifacts -             # commit-ish list on stdin
#   scan-proprietary-engine.sh artifact-baseline <file> < probe output
#                                                       # the ARTIFACT lines <file> does not list
#
# OUTPUT  one violation per line, on stdout:
#   PATH     <commit> <top-level-path> <tree-oid>
#   MARKER   <commit> <file>
#   MANIFEST <commit> <file>
#   ARTIFACT <commit> <path> <blob-oid> <name|magic|archive>
#
# An ARTIFACT path can contain spaces: read the commit as field 2 and the blob and rule as
# the last two fields. Control bytes and backslashes in a path are written as \ooo octal.
# The artifacts probe applies no baseline. Callers that need one pipe its output through the
# artifact-baseline mode with .github/engine-leak-artifact-baseline.txt, which drops a line
# only when that exact blob at that exact path is listed: a changed blob at a listed path, or
# a listed blob at another path, is reported again. An entry's path ends at its first " # ",
# so a path that holds " # " cannot be listed. The pre-push hook reads that file as it is at the
# destination's remote-tracking default branch, and CI, on a push and on its schedule, as the
# default branch holds it, never as the commits being checked hold it.
#
# The trailing tree OID names the engine SNAPSHOT, not the commit that happens to carry
# it. Many commits can carry the same snapshot, so the OID is what CI's baseline is keyed on:
# it distinguishes "content that is already public" from "content that has just leaked",
# which a commit id cannot do.
#
# EXIT    0 clean   1 violations found   2 internal error (callers MUST treat as unsafe)

set -uo pipefail

# --- the rule -------------------------------------------------------------------------
#
# 1. PROPRIETARY_PATHS. Top-level tree entries that ARE the closed engine. This is the
#    load-bearing probe: it is a single tree-entry lookup per commit per path, so it costs
#    effectively nothing no matter how large the engine gets, and it cannot be fooled by
#    renaming a branch. Add a new entry here the day a new closed tree is created.
PROPRIETARY_PATHS="vortx-core stremiox-core"

# 2. Content markers. The safety net for the case the path probe cannot see: the engine
#    moved, was renamed, or was vendored under some other directory. Any file declaring
#    the proprietary SPDX license ref or carrying the closed-source header trips the guard
#    wherever it sits in the tree.
#
#    The literals are assembled from fragments on purpose. Spelled out whole, THIS file
#    would match its own scan and the guard would flag itself on every push.
MARKER_SPDX="LicenseRef-VortX""-Proprietary"
MARKER_HEADER="VortX-Proprietary:"" CLOSED SOURCE"

# 3. Crate manifest names, scoped to *Cargo.toml. Closes the partial-copy gap: someone
#    vendors crates/ranking/ alone, so there is no vortx-core/ top-level entry for probe 1
#    and the copied files carry no licence marker for probe 2. All 29 engine crate
#    manifests declare name = "vortx-<crate>", and the manifest always travels with the
#    crate, so one literal covers every crate with no per-crate convention to decay.
#
#    THE PATHSPEC IS WHAT MAKES THIS SAFE. Unscoped, this literal matches 4 legitimate
#    public files (SubtitlePoolClient.swift, SubtitlePoolConsentContractTests.swift, and
#    two wrangler.toml). Scoped to *Cargo.toml it matches 0 public files and 30 at engine
#    HEAD, measured 2026-07-25. Do NOT add the stremiox- equivalent in any form:
#    desktop/src-tauri/Cargo.toml legitimately declares name = "stremiox-desktop". If a
#    stremiox-core ever becomes real, list its crate names explicitly instead.
MARKER_MANIFEST="name = \"vortx""-"
MANIFEST_PATHSPEC='*Cargo.toml'

# 4. Native binaries and engine build output (the artifacts probe). Probes 1 to 3 look for
#    engine SOURCE. A compiled engine library carries no licence marker and sits under no
#    vortx-core/ path, so it is invisible to them. This probe reads every blob a commit adds
#    or changes and flags it when, compared case-insensitively:
#      - the file name is libvortx_ffi.<anything> or exactly vortx-streaming-server, or
#        matches one of ARTIFACT_ENGINE_ARCHIVES;
#      - any path component ends in one of ARTIFACT_BUNDLE_SUFFIXES or is exactly
#        engine-prelocalize;
#      - the extension is one of ARTIFACT_EXTENSIONS, or the name contains ".so." (libx.so.1);
#      - the file name ends in one of ARTIFACT_ARCHIVE_SUFFIXES, because an archive or an app
#        package carries a native library past every other rule;
#      - the blob starts with Mach-O (feedface feedfacf cefaedfe cffaedfe, fat cafebabe and
#        fat64 cafebabf), ELF (7f454c46) or ar ("!<arch>\n") header bytes, whatever the file
#        is called; or with zip (504b0304, empty archive 504b0506), gzip (1f8b), xz
#        (fd377a585a00), zstd (28b52ffd, the legacy frames 1e, 22 to 27 then b52ffd), 7z
#        (377abcaf271c), RAR 4 (526172211a0700), RAR 5 (526172211a070100), lz4 (04224d18,
#        legacy 02214c18) or bzip2 ("BZh", a block size digit 1 to 9, then the block magic
#        314159265359 or the end-of-stream magic 177245385090 of an empty stream) header
#        bytes, or a zstd or lz4 skippable frame (5? 2a4d18, the magic 0x184D2A50 to 0x184D2A5F
#        little-endian), which both tools skip to reach the next frame; or is a tar archive
#        ("ustar" at offset 257, or a first header whose checksum holds, the pre-POSIX layout
#        with no magic that GNU tar and bsdtar still read); or is a PE image ("MZ" whose header
#        offset at 0x3c points at "PE\0\0" inside the blob, so text that merely starts with MZ
#        passes);
#      - the blob is a Git LFS pointer, whose real object lives on the LFS server, out of reach
#        of every content scan here: it starts with the line
#        "version https://git-lfs.github.com/spec/v1" (or the pre-release hawser or the alpha
#        git-media version line), or its first 1024 bytes hold git-media, hawser or git-lfs
#        together with a line starting "oid sha256:". git-lfs decodes a pointer from the first
#        1024 bytes of a blob of any size, trims leading Unicode white space and finds those
#        words anywhere, so every pointer it accepts meets the second test. A note that quotes
#        a whole pointer in its first 1024 bytes is refused too: indent the oid line.
#    Header bytes, PE images and LFS pointers are all reported as rule "magic".
#
#    RAR and 7z data anywhere in a blob is reported as rule "archive": unrar and 7-Zip search a
#    file for their signature, so an archive behind a stub opens under any name.
#
#    Zip data that neither rule sees (an archive behind a stub under an innocent name, the way
#    self-extracting archives are built: no archive name, no header bytes at the start, yet zip
#    tools open it) is found by its signature. A local file header (504b0304) or an
#    end-of-central-directory record (504b0506) anywhere in the blob opens it, and its member
#    list is read from the blob bytes in memory, never extracted to disk. Every signature counts:
#    zip readers disagree on where an archive starts, which local header fields they trust and
#    where they look for the directory (libarchive, the macOS tar, reads only the low byte of a
#    local header method, opens a file that starts with PK 07 08 or PK00, and searches forward
#    for a directory header), so no test of the bytes around a signature can say that no reader
#    extracts what follows it. The blob is reported as rule "archive" when a member name matches
#    the name rules above (as stored, and with backslashes read as slashes), or a member starts
#    with any of the header bytes above or with MZ, or holds RAR or 7z data anywhere, or holds a
#    zip signature anywhere whose own zip data counts by these same rules (an installer packed
#    inside an archive: each member is unpacked in memory and read whole, so deflate cannot hide
#    it; every member is read, a name that ends in a slash or a backslash included, because unzip
#    writes a member named payload\ as a file), and also, failing closed, when the list cannot
#    be read in full within the limits ARCHIVE_MAX_* below (no directory zipfile can find,
#    corrupt, encrypted, too many members, too many bytes read or unpacked, too large, nested too
#    deep), or when the blob holds zip data the list does not cover. zipfile looks for the
#    directory only in the last 64 KiB, while unzip reads further back, so a directory zipfile
#    cannot find is refused rather than passed. A second end-of-central-directory record, or a
#    local header that no listed member starts at, is refused too: `zip -FF` recovers those
#    entries, and libarchive reads a local header on its own. So is a member whose local header
#    differs from its directory entry in method, flags, CRC, sizes or name: zipfile reads a
#    member with the directory's method, unzip and bsdtar with the local header's. A local header
#    that leaves its sizes to a zip64 field differs too and is refused. So is every member that
#    leaves its CRC and sizes to a data descriptor (flag bit 3), whatever its two headers say:
#    both can hold zeros, and libarchive reading from a pipe (curl | tar -xf -) takes such a
#    member's size from its body, never from a header, so it writes what zipfile reads as empty.
#    And every member body is read whole, past the size its headers give, where zipfile would
#    stop: unzip unpacks the whole body and writes it, so a body that unpacks to any other size
#    is refused, and so is one whose CRC holds only up to that size. The reason goes to stderr.
#    Archives the name or magic rule already flags are not opened: they are refused whatever
#    they hold.
#    Merge commits are read as combined diffs, so a binary that only a merge resolution adds
#    is still seen. Submodule entries (gitlinks) are skipped: they carry no blob.
#
#    Failing closed has a price. The two zip signatures turn up by chance in compressed bytes,
#    about twice in every 2^32 bytes, and zipfile cannot list what follows a chance signature, so
#    a genuine file that holds one is refused: about 0.15 percent of 3 MB screenshots and 0.56
#    percent of 12 MB PNGs. So is a genuine archive behind a stub whose writer streamed it, with
#    data descriptors (zip data at the start of a blob is refused by its header bytes anyway).
#    Such a file takes the reviewed baseline route described at ARTIFACT_ALLOWED_PATHS below,
#    never a rename or a re-encode: its exact blob and path are listed on the default branch
#    first, and the push then goes through.
#
#    Known limits. These shapes pass:
#      - gzip, bzip2, xz, zstd, lz4 or tar data that starts past the first byte of a blob. Their
#        tools do not search a file for it, so it opens only once cut out, and most of their
#        magic is short enough that a search would refuse genuine files by chance. Only RAR, 7z
#        and zip data, whose tools do search, is looked for anywhere.
#      - A tar whose first header fails its checksum. GNU tar skips on to the next header that
#        holds, but a checksum test on every 512-byte block would refuse genuine files by chance.
#      - RAR 1.4 archives ("RE~^", four printable bytes) and formats not named here (cab, cpio,
#        arj, lzh, dmg, iso and the like).
#      - A zip member name given by a Unicode path extra field (0x7075) in its local header.
#        libarchive writes the member under that name, while the name rules read the name the
#        directory gives. The member body is still held to every other rule.
#    And the baseline route trusts what it is told. The pre-push hook reads the baseline at the
#    destination's default branch as this clone's remote-tracking refs record it, so refs moved
#    by hand (git update-ref, git remote set-head to a branch anyone pushed) or an unreviewed
#    push to the default branch let a file through, as --no-verify lets everything through. A
#    symbolic ref that ends at a local branch does not count. CI's sweeps read the default
#    branch on the remote, and its review is what the whole route rests on.
ARTIFACT_EXTENSIONS="so a o dylib dll exe jnilib"
ARTIFACT_ARCHIVE_SUFFIXES=".zip .aar .apk .aab .ipa .jar
    .tar .tgz .tar.gz .tar.xz .tar.zst .tar.bz2 .tbz2 .7z .rar .xz .gz .zst .bz2 .lz4"
ARTIFACT_BUNDLE_SUFFIXES=".xcframework .framework .dsym"
# The engine bundle archives by name (shell patterns), listed on their own so that no future
# change to the archive suffixes can let them through.
ARTIFACT_ENGINE_ARCHIVES="prelocalize.zip localized-objects.zip vortx-engine-*.zip"

# Paths the artifacts probe never reports: one Python regular expression, searched against
# the full path. Empty on purpose: nothing this repository tracks is a native binary, and the
# one tracked archive (the Gradle wrapper jar) is in the artifact baseline by its exact blob,
# so a changed jar is still reported. An entry needs the same review as a baseline entry. A
# genuine file the probe refuses by chance takes the baseline route instead, never a path here:
# a reviewed commit that adds "<blob-oid> <path> # <reason>" to
# .github/engine-leak-artifact-baseline.txt lands on the default branch first (it carries no
# binary, so it pushes). The pre-push hook filters its hits through that file as it is at the
# destination's remote-tracking default branch, so a fetch and a second push carry the file, and
# CI filters through that file as the default branch holds it, so the pushed ref needs no rebase.
ARTIFACT_ALLOWED_PATHS=""

# The probe itself. Python because it has to read the first bytes of every blob in a stream of
# blob contents, which the shell cannot do without one process per blob. One `git diff-tree
# --stdin` and one `git cat-file --batch` serve the whole commit list, so the full history of
# this repository reads in seconds. Kept inline so the installed copy of this file stays
# self-contained (install-git-hooks.sh copies this one file).
ARTIFACT_PROBE_PY='
import copy, fnmatch, io, re, struct, subprocess, sys, threading

def die(msg):
    sys.stderr.write("scan-proprietary-engine: %s\n" % msg)
    sys.exit(2)

exts = set(sys.argv[1].split())
allowed = re.compile(sys.argv[2]) if sys.argv[2] else None
archive_suffixes = tuple(sys.argv[3].split())
bundle_suffixes = tuple(sys.argv[4].split())
engine_archives = sys.argv[5].split()
if not (exts and archive_suffixes and bundle_suffixes and engine_archives):
    die("artifact rule lists are empty, refusing to report clean")
MAGIC = (
    # Mach-O (thin, fat, fat64), ELF, ar
    b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf", b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf", b"\x7fELF", b"!<arch>\n",
    # zip (local header, empty archive), gzip, xz, zstd, 7z, RAR 4 and 5, lz4 frame and legacy
    # frame
    b"PK\x03\x04", b"PK\x05\x06", b"\x1f\x8b", b"\xfd7zXZ\x00", b"\x28\xb5\x2f\xfd",
    b"7z\xbc\xaf\x27\x1c", b"Rar!\x1a\x07\x00", b"Rar!\x1a\x07\x01\x00", b"\x04\x22\x4d\x18",
    b"\x02\x21\x4c\x18",
)
# Header bytes with a variable part: bzip2 ("BZh", the block size digit, then the block magic,
# or the end-of-stream magic of an empty stream that bzip2 -d reads past), a zstd or lz4
# skippable frame (magic 0x184D2A50 to 0x184D2A5F, little-endian), and the zstd legacy frames
# v0.1 to v0.7.
MAGIC_PATTERN = re.compile(rb"BZh[1-9](?:\x31\x41\x59\x26\x53\x59|\x17\x72\x45\x38\x50\x90)"
                           rb"|[\x50-\x5f]\x2a\x4d\x18|[\x1e\x22-\x27]\xb5\x2f\xfd")
# Git LFS pointers: the current spec line, and the pre-release and alpha ones git-lfs still reads
LFS_LINES = (
    b"version https://git-lfs.github.com/spec/v1", b"version https://hawser.github.com/spec/v1",
    b"version http://git-media.io/v/2",
)
# Any other pointer git-lfs accepts: one of the words its decoder looks for, anywhere, and an
# oid line, both within the first HEAD_BYTES.
LFS_WORD = re.compile(rb"git-media|hawser|git-lfs")
LFS_OID = re.compile(rb"(?:^|\n)oid sha256:")
# Archives whose tools find them anywhere in a file, past a stub, the way self-extractors work:
# unrar and 7-Zip search for these signatures: RAR 4 and RAR 5 ("Rar!\x1a\x07" then 00, or
# 01 00) and 7z.
RAR = b"Rar!\x1a\x07"
RAR_VERSIONS = (b"\x00", b"\x01\x00")
SEVENZ = b"7z\xbc\xaf\x27\x1c"
HEAD_BYTES = 1024       # the PE header offset at 0x3c, a tar header (512 bytes, its magic at
                        # 257), and the 1024 bytes git-lfs decodes a pointer from
CHUNK = 1 << 20
EOCD = b"PK\x05\x06"    # end-of-central-directory record
LOCAL = b"PK\x03\x04"   # local file header
LOCAL_HEADER = struct.Struct("<4s2B4HL2L2H")    # the fixed 30 bytes, as zipfile reads them
DEFERRED = 0x08         # flag bit 3: the CRC and sizes are in a data descriptor after the body
# Bytes carried from one read into the next, so that a signature that crosses the boundary is
# still seen whole: the longest one searched for anywhere (RAR 5, 8 bytes) less one.
KEEP = len(RAR) + len(RAR_VERSIONS[1]) - 1
ARCHIVE_MAX_BYTES = 16 << 20    # larger zip data is not opened, and counts
ARCHIVE_MAX_MEMBERS = 4096      # a longer member list counts
ARCHIVE_MAX_READ = 8 << 20      # bytes zipfile reads from one blob while listing and reading
                                # members, at every depth
ARCHIVE_MAX_UNPACKED = 32 << 20 # member bytes unpacked from one blob, at every depth
ARCHIVE_MAX_DEPTH = 4           # zip data in a member of zip data in a member, and so on
HEX = re.compile(rb"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")

def offsets(data, sig):
    """The offsets at which sig starts in data, in order."""
    at = data.find(sig)
    while at >= 0:
        yield at
        at = data.find(sig, at + 1)

def holds_zip(data):
    """Whether these bytes hold a zip local header or end record signature anywhere. Every one
    counts: zip readers disagree on where an archive starts, which local header fields they
    trust and where they look for the directory, so no test of the bytes around a signature can
    say that no reader extracts what follows it."""
    return LOCAL in data or EOCD in data

def find_anywhere(data):
    """The first RAR or 7z signature wholly inside these bytes, as (label, offset), or
    (None, -1)."""
    hits = []
    at = data.find(RAR)
    while at >= 0:
        if data.startswith(RAR_VERSIONS, at + len(RAR)):
            hits.append((at, "RAR"))
            break
        at = data.find(RAR, at + 1)
    at = data.find(SEVENZ)
    if at >= 0:
        hits.append((at, "7z"))
    return min(hits)[::-1] if hits else (None, -1)

def git(args, data):
    try:
        p = subprocess.run(["git"] + args, input=data,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as e:
        die("cannot run git: %s" % e)
    if p.returncode != 0:
        die("git %s failed (rc=%d): %s" % (args[0], p.returncode,
            p.stderr.decode("utf-8", "replace").strip()))
    return p.stdout

# An empty list is an error, not a clean result, exactly as in probe_paths.
wanted = [w.strip() for w in sys.stdin.buffer.read().split(b"\n") if w.strip()]
if not wanted:
    die("no commit-ish arrived on stdin")

# Every commit-ish must resolve to a commit, or the scan cannot vouch for it.
answers = git(["cat-file", "--batch-check=%(objectname) %(objecttype)"],
              b"".join(w + b"^{commit}\n" for w in wanted)).splitlines()
if len(answers) != len(wanted):
    die("could not read every commit, refusing to report clean")
commits, seen = [], set()
for w, a in zip(wanted, answers):
    f = a.split()
    if len(f) != 2 or f[1] != b"commit" or not HEX.match(f[0]):
        die("unresolvable commit-ish: %s" % w.decode("utf-8", "replace"))
    if f[0] not in seen:
        seen.add(f[0])
        commits.append(f[0])

# Raw combined diffs, NUL separated: "<commit>" then pairs of ":<modes> <oids> <status>" and
# "<path>". N leading colons mean N parents: N+1 modes, then N+1 oids, the last being the
# result. -c lists, for a merge, only paths that differ from every parent.
raw = git(["diff-tree", "--stdin", "-r", "--root", "-c", "--no-renames",
           "--diff-filter=AMT", "-z"], b"".join(c + b"\n" for c in commits))
tokens = raw.split(b"\0")
entries, cur, i = [], None, 0
while i < len(tokens):
    t = tokens[i]
    if not t:
        i += 1
        continue
    if not t.startswith(b":"):
        if not HEX.match(t):
            die("unexpected git diff-tree output")
        cur, i = t, i + 1
        continue
    if cur is None or i + 1 >= len(tokens):
        die("unexpected git diff-tree output")
    n = len(t) - len(t.lstrip(b":"))
    f = t[n:].split(b" ")
    if len(f) < 2 * n + 3:
        die("unexpected git diff-tree output")
    mode, oid, path = f[n], f[2 * n + 1], tokens[i + 1]
    i += 2
    if mode == b"160000" or not oid.strip(b"0"):
        continue
    entries.append((cur, path, oid))

def name_rule(path):
    parts = path.lower().split("/")
    base = parts[-1]
    if base.startswith("libvortx_ffi.") or base == "vortx-streaming-server":
        return True
    if any(fnmatch.fnmatchcase(base, n) for n in engine_archives):
        return True
    if any(p.endswith(bundle_suffixes) or p == "engine-prelocalize" for p in parts):
        return True
    if base.endswith(archive_suffixes):
        return True
    if "." in base and base.rsplit(".", 1)[1] in exts:
        return True
    return ".so." in base

hits, need, queued = [], [], set()
for commit, path, oid in entries:
    text = path.decode("utf-8", "surrogateescape")
    if allowed is not None and allowed.search(text):
        continue
    if name_rule(text):
        hits.append((commit, path, oid, b"name"))
        continue
    hits.append((commit, path, oid, None))
    if oid not in queued:
        queued.add(oid)
        need.append(oid)

def read_blob(out, oid, size):
    """Stream one blob from git cat-file --batch. Returns its first HEAD_BYTES, the four bytes
    a PE header offset points at (empty when the blob is not an MZ image with an offset inside
    it), wherever in the blob they sit, whether it holds a zip local header or end record
    signature anywhere, and the first RAR or 7z signature anywhere in it with its offset (None
    when there is none). The last KEEP bytes of each chunk are carried into the next, so a
    signature that crosses a chunk boundary is still seen whole. Once the first bytes alone
    settle the magic rule, the rest of the blob is read past unsearched."""
    head, pe, pe_at, pos, carry, zipsig = b"", b"", -1, 0, b"", False
    found, settled = None, False
    while pos < size:
        chunk = out.read(min(size - pos, CHUNK))
        if not chunk:
            die("short read on blob %s" % oid.decode("ascii", "replace"))
        if len(head) < HEAD_BYTES:
            head += chunk[:HEAD_BYTES - len(head)]
            if pe_at < 0 and len(head) >= 0x40 and head[:2] == b"MZ":
                at = int.from_bytes(head[0x3c:0x40], "little")
                if at + 4 <= size:
                    pe_at = at
            if len(head) == min(HEAD_BYTES, size):
                settled = head_magic(head)
        if pe_at >= 0 and len(pe) < 4:
            start = pe_at + len(pe) - pos
            if 0 <= start < len(chunk):
                pe += chunk[start:start + 4 - len(pe)]
        if not settled:
            window, base = carry + chunk, pos - len(carry)
            if found is None:
                sig, at = find_anywhere(window)
                if sig:
                    found = (sig, base + at)
            zipsig = zipsig or holds_zip(window)
            carry = window[-KEEP:]
        pos += len(chunk)
    if out.read(1) != b"\n":
        die("unexpected git cat-file output")
    if 0 <= pe_at and pe_at + 4 <= len(head):
        pe = head[pe_at:pe_at + 4]
    return head, pe, zipsig, found

def tar_header(block):
    """Whether these bytes open with a tar header whose checksum holds: the test GNU tar and
    bsdtar apply to a header that carries no ustar magic, the pre-POSIX (v7) layout. The
    checksum is the sum of the 512 header bytes with its own field counted as spaces, unsigned
    or signed, written in octal."""
    if len(block) < 512:
        return False
    field = block[148:156].split(b"\0", 1)[0].strip()
    if not field or field.strip(b"01234567"):
        return False
    rest = block[:148] + b" " * 8 + block[156:512]
    unsigned = sum(rest)
    signed = unsigned - 256 * sum(1 for c in rest if c > 0x7f)
    return int(field, 8) in (unsigned, signed)

def header_rule(head):
    """Native or archive header bytes at the start of these bytes."""
    return (head.startswith(MAGIC) or MAGIC_PATTERN.match(head) is not None
            or head[257:262] == b"ustar" or tar_header(head))

def head_magic(head):
    """The magic rule as far as the first HEAD_BYTES of a blob settle it."""
    return (header_rule(head) or head.startswith(LFS_LINES)
            or (LFS_WORD.search(head) is not None and LFS_OID.search(head) is not None))

def magic_rule(head, pe):
    return head_magic(head) or pe == b"PE\0\0"

class Meter:
    """What one blob may still cost: bytes zipfile reads, and member bytes unpacked, counted
    across every archive nested in it."""
    def __init__(self):
        self.read = ARCHIVE_MAX_READ
        self.unpacked = ARCHIVE_MAX_UNPACKED

class Budget(io.BytesIO):
    """Zip bytes for zipfile, counting every byte it reads against the blob meter."""
    def __init__(self, data, meter):
        super().__init__(data)
        self.meter = meter
    def read(self, n=-1):
        data = super().read(n)
        self.meter.read -= len(data)
        if self.meter.read < 0:
            raise OverflowError("listing read more than %d bytes" % ARCHIVE_MAX_READ)
        return data
    def read1(self, n=-1):
        return self.read(n)
    def readinto(self, b):
        data = self.read(len(b))
        b[:len(data)] = data
        return len(data)

def local_header_mismatch(data, member):
    """The first field in which the local header of this member differs from its central
    directory entry, or None when they agree. zipfile reads a member with the method in the
    directory, unzip and bsdtar with the method in the local header, so only a member whose
    two headers agree reads the same to all of them. header_offset already counts any stub in
    front of the archive."""
    at = member.header_offset
    fixed = data[at:at + LOCAL_HEADER.size] if at >= 0 else b""
    if len(fixed) != LOCAL_HEADER.size:
        return "no local header"
    sig, _, _, flags, method, _, _, crc, csize, usize, nlen, _ = LOCAL_HEADER.unpack(fixed)
    name = data[at + LOCAL_HEADER.size:at + LOCAL_HEADER.size + nlen]
    listed = member.orig_filename.encode("utf-8" if member.flag_bits & 0x800 else "cp437")
    for field, local, central in (("signature", sig, LOCAL), ("flags", flags, member.flag_bits),
                                  ("method", method, member.compress_type),
                                  ("CRC", crc, member.CRC),
                                  ("compressed size", csize, member.compress_size),
                                  ("size", usize, member.file_size), ("name", name, listed)):
        if local != central:
            return field
    return None

def read_member(archive, member, meter):
    """The whole of one member, unpacked in memory, counted against the blob meter. zipfile stops
    at the size the headers give, while unzip unpacks the whole body and writes it, so the member
    is read through a copy whose size cannot stop it: zipfile then checks the CRC over the whole
    body, and the caller compares its length with that size."""
    whole = copy.copy(member)
    whole.file_size = ARCHIVE_MAX_UNPACKED + 1
    parts = []
    with archive.open(whole) as f:
        while True:
            piece = f.read(1 << 16)
            if not piece:
                return b"".join(parts)
            meter.unpacked -= len(piece)
            if meter.unpacked < 0:
                raise OverflowError("members unpack to more than %d bytes"
                                    % ARCHIVE_MAX_UNPACKED)
            parts.append(piece)

def member_reason(body, depth, meter):
    """Why the bytes of one member count, or None. A member is held to the header bytes rules,
    and searched for RAR, 7z and zip data anywhere in it, as a blob is: an installer packed in
    an archive is still an installer. Zip data found in it is opened in turn."""
    if header_rule(body[:HEAD_BYTES]) or body.startswith(b"MZ"):
        return "starts with native or archive header bytes"
    sig, at = find_anywhere(body)
    if sig:
        return "holds %s data at offset %d" % (sig, at)
    if holds_zip(body):
        if depth >= ARCHIVE_MAX_DEPTH:
            return "holds zip data nested more than %d deep" % ARCHIVE_MAX_DEPTH
        inner = zip_reason(body, depth + 1, meter)
        if inner:
            return "holds zip data (%s)" % inner
    return None

def archive_reason(oid, size):
    """Why this zip data counts as an artifact, or None when every member was read and none
    matched. The blob is read from git into memory; nothing is extracted to disk."""
    if size > ARCHIVE_MAX_BYTES:
        return "larger than %d bytes, not opened" % ARCHIVE_MAX_BYTES
    data = git(["cat-file", "blob", oid.decode("ascii")], None)
    if len(data) != size:
        die("short read on blob %s" % oid.decode("ascii", "replace"))
    try:
        return zip_reason(data, 1, Meter())
    except OverflowError as e:
        return str(e)

def zip_reason(data, depth, meter):
    """Why the zip data in these bytes counts, or None. Raises OverflowError past the meter."""
    # zipfile reads the last record in its window; zip -FF recovers the archive an earlier
    # one closes, so a second record leaves zip data the listing below would not cover. Every
    # record and every local header counts, here and below, failing closed.
    ends = data.count(EOCD)
    if ends > 1:
        return "%d end-of-central-directory records" % ends
    import zipfile
    try:
        with zipfile.ZipFile(Budget(data, meter)) as archive:
            members = archive.infolist()
            if len(members) > ARCHIVE_MAX_MEMBERS:
                return "more than %d members" % ARCHIVE_MAX_MEMBERS
            # Every local header must start a listed member: zip -FF recovers the others, and
            # libarchive reads a local header on its own. header_offset already counts the stub
            # in front of the archive.
            starts = {member.header_offset for member in members}
            for at in offsets(data, LOCAL):
                if at not in starts:
                    return "a local header at offset %d that no listed member starts at" % at
            for member in members:
                # The name rules see the name as stored and with backslashes read as slashes:
                # zipfile on a POSIX host keeps a backslash, unzip writes one as part of a file
                # name when the archive says it came from a Unix host, and turns it into a
                # directory separator otherwise.
                name = member.filename
                if name_rule(name) or name_rule(name.replace("\\", "/")):
                    return "member %s matches a name rule" % name
                differs = local_header_mismatch(data, member)
                if differs:
                    return ("member %s local header differs from the central directory (%s)"
                            % (name, differs))
                # Flag bit 3: the CRC and sizes follow the body in a data descriptor. The two
                # headers agree by now, but both may hold zeros, and a streaming reader (a pipe
                # into libarchive) takes the size from the body itself, never from a header, so
                # what zipfile reads below says nothing about what that reader writes.
                if member.flag_bits & DEFERRED:
                    return "member %s leaves its CRC and sizes to a data descriptor" % name
                # Every member is read, whatever its name says: a name that ends in a slash or a
                # backslash still carries bytes, and unzip writes a member named payload\ as a
                # file holding them.
                try:
                    body = read_member(archive, member, meter)
                except OverflowError:
                    raise
                except Exception as e:
                    return "member %s cannot be read (%s: %s)" % (name, type(e).__name__, e)
                if len(body) != member.file_size:
                    return ("member %s unpacks to %d bytes where its headers say %d"
                            % (name, len(body), member.file_size))
                why = member_reason(body, depth, meter)
                if why:
                    return "member %s %s" % (name, why)
    except OverflowError:
        raise
    except Exception as e:
        return "cannot be listed (%s: %s)" % (type(e).__name__, e)
    return None

# Every candidate blob, one cat-file process for all of them. A writer thread feeds the oids
# so a large answer never deadlocks against a full input pipe.
verdict, zipdata, sizes, notes = {}, [], {}, {}
if need:
    p = subprocess.Popen(["git", "cat-file", "--batch"],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    def feed():
        try:
            for o in need:
                p.stdin.write(o + b"\n")
            p.stdin.close()
        except OSError:
            pass
    writer = threading.Thread(target=feed, daemon=True)
    writer.start()
    out = p.stdout
    for o in need:
        h = out.readline().split()
        if len(h) != 3 or h[0] != o or h[1] != b"blob":
            die("could not read blob %s" % o.decode("ascii", "replace"))
        size = int(h[2])
        head, pe, zipsig, found = read_blob(out, o, size)
        if magic_rule(head, pe):
            verdict[o] = b"magic"
        elif found is not None:
            verdict[o] = b"archive"
            notes[o] = b"%s data at offset %d" % (found[0].encode(), found[1])
        elif zipsig:
            zipdata.append(o)
            sizes[o] = size
    writer.join()
    if p.wait() != 0:
        die("git cat-file failed")

def shown(path):
    return b"".join(b"\\%03o" % c if c < 0x20 or c == 0x7f or c == 0x5c else bytes([c])
                    for c in path)

# Zip data the name and magic rules did not see: open it once the batch read is done.
for o in zipdata:
    reason = archive_reason(o, sizes[o])
    if reason is not None:
        verdict[o] = b"archive"
        notes[o] = shown(reason.encode("utf-8", "surrogateescape"))

w = sys.stdout.buffer
for commit, path, oid, rule in hits:
    if rule is None:
        rule = verdict.get(oid)
        if rule is None:
            continue
        if rule == b"archive":
            sys.stderr.buffer.write(b"scan-proprietary-engine: archive " + shown(path) + b" "
                                    + oid + b": " + notes[oid] + b"\n")
            sys.stderr.buffer.flush()
    w.write(b"ARTIFACT " + commit + b" " + shown(path) + b" " + oid + b" " + rule + b"\n")
w.flush()
'

die() { printf 'scan-proprietary-engine: %s\n' "$*" >&2; exit 2; }

# Probe a list of commit-ish (stdin, one per line) for the proprietary top-level paths.
#
# One `git cat-file --batch-check` process handles the entire list, so the cost is one
# process spawn plus an O(1) tree-entry lookup per commit per path. It reads tree entries
# directly, so no attribute, encoding or file content can hide one. Measured on the VortX
# repo: 1703 commits x 2 paths in 0.22s. Cheap enough that nobody is tempted to skip it,
# which was an explicit design constraint: a guard people route around protects nothing.
probe_paths() {
    local commits path commit expected st
    commits="$(cat)"
    commits="$(printf '%s\n' "$commits" | awk 'NF')"

    # An empty list is an ERROR, not a clean result. Callers only invoke this when they
    # have refs to check, so "nothing arrived" means the pipe, the shell, or git broke.
    # Reading that as "clean" is precisely how a guard fails open.
    [ -n "$commits" ] || die "no commit-ish arrived on stdin"
    expected=$(printf '%s\n' "$commits" | wc -l | tr -d ' ')

    # Two kinds of probe go through one `git cat-file` pass:
    #   "<c> <c> :self:"        proves the commit is actually readable here
    #   "<c>:<path> <c> <path>" asks whether the proprietary tree is in it
    # `--batch-check='%(objectname) %(objecttype) %(rest)'` answers "<oid> <type> <label>"
    # on a hit and "<input> missing" otherwise. A missing :self: line means we could not
    # see the commit at all, so its silence proves nothing and the scan must be failed.
    {
        printf '%s\n' "$commits" | while IFS= read -r commit; do
            printf '%s %s :self:\n' "$commit" "$commit"
        done
        for path in $PROPRIETARY_PATHS; do
            printf '%s\n' "$commits" | while IFS= read -r commit; do
                printf '%s:%s %s %s\n' "$commit" "$path" "$commit" "$path"
            done
        done
    } | git cat-file --batch-check='%(objectname) %(objecttype) %(rest)' 2>/dev/null \
      | awk -v expected="$expected" '
            $2 == "tree" || $2 == "blob"      { print "PATH   ", $3, $4, $1; next }
            $2 == "commit" || $2 == "tag"     { seen++; next }
            # "<token> missing": a token with a colon is a path that is simply absent
            # (the good case); a token without one is a commit we could not resolve.
            $2 == "missing" && index($1,":")==0 { print "unresolvable commit-ish: " $1 > "/dev/stderr"; bad++ }
            END { if (bad > 0 || seen != expected) exit 3 }
        '

    st=("${PIPESTATUS[@]}")
    [ "${st[1]}" -eq 0 ] || die "git cat-file failed (rc=${st[1]})"
    [ "${st[2]}" -eq 0 ] || die "could not read every commit being pushed, refusing to report clean"
}

# Sweep one tree for the content markers.
#
# Deliberately scoped to a single tree rather than to every commit in the push: a marker
# sweep reads blob contents, which is orders of magnitude more work than a tree-entry
# lookup, and a renamed or relocated engine is visible at the tip by definition. Measured
# on the VortX repo: 0.17s for the whole tree.
#
# Every blob is read as bytes, whatever .gitattributes says about it. A committed
# .gitattributes can mark engine source binary, -diff or -text, and one NUL byte makes git
# call a file binary; `git grep -I` would skip both. -a (--text) turns binary detection off,
# so no attribute is ever consulted, and --no-textconv keeps a configured diff driver from
# showing grep anything but the stored bytes. Never add -I here.
GREP_ALL_BYTES="-a --no-textconv"
probe_markers() {
    local commit="$1" rc out hits=""

    # shellcheck disable=SC2086
    out="$(git grep $GREP_ALL_BYTES -l -F -e "$MARKER_SPDX" -e "$MARKER_HEADER" "$commit" -- . 2>/dev/null)"
    rc=$?
    case "$rc" in
        0) hits="$hits$(printf '%s\n' "$out" | sed 's/^\([^:]*\):/MARKER   \1 /')"$'\n' ;;
        1) : ;;                       # git grep: no matches, tree is clean
        *) die "git grep failed on $commit (rc=$rc)" ;;
    esac

    # Second pass rather than another -e on the first: this literal is only safe under the
    # manifest pathspec, and a shared invocation would silently unscope it.
    # shellcheck disable=SC2086
    out="$(git grep $GREP_ALL_BYTES -l -F -e "$MARKER_MANIFEST" "$commit" -- "$MANIFEST_PATHSPEC" 2>/dev/null)"
    rc=$?
    case "$rc" in
        0) hits="$hits$(printf '%s\n' "$out" | sed 's/^\([^:]*\):/MANIFEST \1 /')"$'\n' ;;
        1) : ;;
        *) die "git grep failed on $commit (rc=$rc, manifest probe)" ;;
    esac

    printf '%s' "$hits" | awk 'NF'
}

# Probe a list of commit-ish (stdin, one per line) for native binaries and engine build output
# among the blobs each commit adds or changes. Rules: see ARTIFACT_EXTENSIONS above.
probe_artifacts() {
    command -v python3 >/dev/null 2>&1 || die "python3 is required by the artifacts probe"
    python3 -I -c "$ARTIFACT_PROBE_PY" "$ARTIFACT_EXTENSIONS" "$ARTIFACT_ALLOWED_PATHS" \
        "$ARTIFACT_ARCHIVE_SUFFIXES" "$ARTIFACT_BUNDLE_SUFFIXES" "$ARTIFACT_ENGINE_ARCHIVES"
}

# Filter probe output (ARTIFACT lines on stdin) through an artifact baseline, printing the lines
# whose "<blob-oid> <path>" the baseline does not list. A baseline line is blank, a comment (its
# first character that is not white space is #), or an entry "<blob-oid> <path>", which may end
# in " # <reason>": the path ends at the first " # ", so a path that holds one cannot be listed,
# and such a file stays refused. Any other line is an error, so a mistyped entry cannot pass for
# a reviewed one and a file that is not a baseline cannot pass for an empty one. Input that is
# not probe output, or a baseline that cannot be read, is an error too: a filter that guesses
# would fail open.
filter_artifact_baseline() {
    local baseline="$1"
    [ -f "$baseline" ] && [ -r "$baseline" ] || die "artifact baseline not readable: $baseline"
    BASELINE="$baseline" awk '
        FILENAME == ENVIRON["BASELINE"] {
            if ($0 ~ /^[ \t\r]*$/ || $0 ~ /^[ \t]*#/) next
            key = $0
            cut = index(key, " # ")
            if (cut > 0) key = substr(key, 1, cut - 1)
            sub(/[ \t]+$/, "", key)
            if (!match(key, /^[0-9a-f]+ /) || (RLENGTH != 41 && RLENGTH != 65) ||
                length(key) == RLENGTH) {
                printf "scan-proprietary-engine: artifact baseline %s line %d is not a comment or an entry\n",
                    FILENAME, FNR > "/dev/stderr"
                bad = 1
                exit
            }
            known[key] = 1
            next
        }
        NF == 0 { next }
        $1 != "ARTIFACT" || NF < 5 {
            printf "scan-proprietary-engine: not an ARTIFACT line: %s\n", $0 > "/dev/stderr"
            bad = 1
            exit
        }
        {
            p = $0; sub(/^ARTIFACT [^ ]+ /, "", p); sub(/ [^ ]+ [^ ]+$/, "", p)
            if (!(($(NF - 1) " " p) in known)) print
        }
        END { if (bad) exit 3 }
    ' "$baseline" -
}

mode="${1:-}"
shift 2>/dev/null || true

# Every probe runs in a command substitution, so a `die` inside one exits the SUBSHELL,
# not this script. Capturing the status and re-raising it is what keeps an internal error
# from being read as "clean" -- silently passing on a broken probe is the one failure this
# whole file exists to prevent.
violations=""
rc=0
case "$mode" in
    paths)
        [ $# -gt 0 ] || die "usage: $0 paths <commit-ish>... | -"
        if [ "$1" = "-" ]; then
            violations="$(probe_paths)"; rc=$?
        else
            violations="$(printf '%s\n' "$@" | probe_paths)"; rc=$?
        fi
        ;;
    markers)
        [ $# -eq 1 ] || die "usage: $0 markers <commit-ish>"
        violations="$(probe_markers "$1")"; rc=$?
        ;;
    artifacts)
        [ $# -gt 0 ] || die "usage: $0 artifacts <commit-ish>... | -"
        if [ "$1" = "-" ]; then
            violations="$(probe_artifacts)"; rc=$?
        else
            violations="$(printf '%s\n' "$@" | probe_artifacts)"; rc=$?
        fi
        ;;
    artifact-baseline)
        [ $# -eq 1 ] || die "usage: $0 artifact-baseline <baseline-file> < probe output"
        violations="$(filter_artifact_baseline "$1")"; rc=$?
        ;;
    *)
        die "usage: $0 {paths|markers|artifacts|artifact-baseline} ..."
        ;;
esac
[ "$rc" -eq 0 ] || exit 2

[ -n "$violations" ] || exit 0
printf '%s\n' "$violations"
exit 1
