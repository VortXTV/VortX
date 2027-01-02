"""Source contracts for the Top Shelf spotlight: text checks on the sources, not rendered UI or device evidence.

Run with `python3 scripts/tests/test_top_shelf_plus_contract.py`. It needs nothing but Python, stops at the
first failed check with a non-zero exit status and prints how many checks passed.

Each contract is a function that takes source text and raises ValueError when the text breaks the rule. It is
checked on the real sources and on broken copies of them that it must refuse, so a rule that has stopped
checking anything fails here instead of passing quietly. To add a contract, write the function and register
one `@check` for the real sources and one for each broken copy.
"""
from pathlib import Path
from typing import Callable, Dict, List, Tuple
import json
import re
import sys


ROOT = Path(__file__).resolve().parents[2]
SNAPSHOT = ROOT / "app/SourcesShared/TopShelfSnapshot.swift"
ROUTER = ROOT / "app/SourcesTV/DeepLinkRouter.swift"

CHECKS: List[Tuple[str, Callable[[], None]]] = []


def check(name: str) -> Callable[[Callable[[], None]], Callable[[], None]]:
    """Register one named check. Checks run in the order they are written."""
    def register(function: Callable[[], None]) -> Callable[[], None]:
        CHECKS.append((name, function))
        return function
    return register


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def rejects(contract: Callable[..., None], *sources: str) -> None:
    """Pass only when `contract` refuses `sources`."""
    try:
        contract(*sources)
    except ValueError:
        return
    raise ValueError("a broken source passed this contract")


def changed(source: str, old: str, new: str) -> str:
    """`source` with the one occurrence of `old` replaced, so a broken copy can never be an unchanged copy."""
    if source.count(old) != 1:
        raise ValueError(f"expected exactly one {old!r} to build a broken copy from")
    return source.replace(old, new, 1)


# Reading Swift text

def scan(source: str, keep_literals: bool) -> str:
    """`source` with its comments removed.

    When `keep_literals` is false the text of every string literal is removed as well, which leaves code only:
    what stands outside the literals and inside each `\\( )` interpolation. So a word found in the result is a
    word the compiler reads as code, and a `//` inside a literal (as in a link) never starts a comment.

    This reads the few Swift files named in this script, not Swift in general. It does not know multi-line or
    raw string literals and refuses a source that has one.
    """
    if '"""' in source or '#"' in source:
        raise ValueError("a multi-line or raw string literal is outside what this scanner reads")
    out: List[str] = []
    end = len(source)

    def code(i: int, in_interpolation: bool) -> int:
        depth = 0
        while i < end:
            two = source[i:i + 2]
            if two == "//":
                while i < end and source[i] != "\n":
                    i += 1
                continue
            if two == "/*":
                close = source.find("*/", i + 2)
                i = end if close < 0 else close + 2
                continue
            ch = source[i]
            if ch == '"':
                i = literal(i)
                continue
            if in_interpolation:
                if ch == "(":
                    depth += 1
                elif ch == ")":
                    if depth == 0:
                        return i
                    depth -= 1
            out.append(ch)
            i += 1
        return i

    def literal(i: int) -> int:
        out.append('"')
        i += 1
        while i < end:
            ch = source[i]
            if ch == "\\" and source[i + 1:i + 2] == "(":
                out.append("\\(" if keep_literals else " ")
                i = code(i + 2, True) + 1
                out.append(")" if keep_literals else " ")
            elif ch == "\\":
                if keep_literals:
                    out.append(source[i:i + 2])
                i += 2
            elif ch == '"':
                out.append('"')
                return i + 1
            elif ch == "\n":
                raise ValueError("a string literal runs past the end of its line")
            else:
                if keep_literals:
                    out.append(ch)
                i += 1
        return i

    code(0, False)
    return "".join(out)


def closing(text: str, opening: int, pairs: str = "{}") -> int:
    """Index of the bracket that closes the one at `opening`."""
    depth = 0
    for i in range(opening, len(text)):
        if text[i] == pairs[0]:
            depth += 1
        elif text[i] == pairs[1]:
            depth -= 1
            if depth == 0:
                return i
    raise ValueError(f"unbalanced {pairs} in the source")


def block(code: str, anchor: str) -> str:
    """What stands between the braces that follow the one occurrence of `anchor` in comment-free code."""
    if code.count(anchor) != 1:
        raise ValueError(f"expected exactly one {anchor!r}")
    opening = code.index("{", code.index(anchor))
    return code[opening + 1:closing(code, opening)]


def mentions(code: str, name: str) -> bool:
    """Whether `name` stands in `code` as a whole word, so `id` is not found inside `width`."""
    return re.search(rf"(?<![A-Za-z0-9_]){re.escape(name)}(?![A-Za-z0-9_])", code) is not None


# The link grammar and its one consumer

LINK_ENUM = "enum Link: Equatable"
LINK_SWITCH = "switch link"
TRAILER_CASE = "        case trailer(type: String, id: String)\n"
TRAILER_ARM = "        case let .trailer(type, id):\n"
ROUTER_LOG = 'DiagnosticsLog.log("deeplink", "trailer detail type=\\(type)")'
DEEPLINK_LOG = re.compile(r'DiagnosticsLog\.log\(\s*"deeplink"')


def link_cases(snapshot: str) -> List[str]:
    """The case names of `TopShelfSnapshot.Link`, read from the enum's own source."""
    body = block(scan(snapshot, keep_literals=False), LINK_ENUM)
    names: List[str] = []
    for line in re.findall(r"(?<![A-Za-z0-9_])case\s+([^\n]+)", body):
        previous = None
        while previous != line:
            previous, line = line, re.sub(r"\([^()]*\)", "", line)
        names += [name.strip() for name in line.split(",") if name.strip()]
    if not names or any(re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name) is None for name in names):
        raise ValueError(f"could not read the cases of the link enum: {names}")
    return names


def grammar_contract(snapshot: str) -> None:
    """The grammar has the two kinds of link a Top Shelf item carries."""
    names = link_cases(snapshot)
    for needed in ("open", "trailer"):
        if needed not in names:
            raise ValueError(f"the link enum has no case {needed!r} (found {names})")


def router_contract(snapshot: str, router: str) -> None:
    """The router's switch names every link case and has no catch-all.

    The tvOS app and VortX Lite both compile the router, and no slice test does. With every case named here, a
    case added to the enum fails this check until the router handles it.
    """
    body = block(scan(router, keep_literals=False), LINK_SWITCH)
    if re.search(r"(?<![A-Za-z0-9_])default\s*:", body) or "@unknown" in body:
        raise ValueError("the router's switch over a link may not have a catch-all case")
    for name in link_cases(snapshot):
        if re.search(rf"(?<![A-Za-z0-9_])case\s+(?:let\s+|var\s+)?\.{name}(?![A-Za-z0-9_])", body) is None:
            raise ValueError(f"the router's switch does not name the link case {name!r}")


def log_contract(source: str) -> None:
    """No `deeplink` log line uses a title id.

    A link names what a viewer chose. The log says which action and which type arrived and nothing that
    identifies the title, whether by interpolation, by concatenation or through a member.
    """
    text = scan(source, keep_literals=True)
    calls = [match.start() for match in DEEPLINK_LOG.finditer(text)]
    if not calls:
        raise ValueError("expected at least one deeplink log line")
    for start in calls:
        opening = text.index("(", start)
        statement = text[start:closing(text, opening, "()") + 1]
        if mentions(scan(statement, keep_literals=False), "id"):
            raise ValueError(f"a deeplink log line uses an id: {statement}")


@check("the link grammar has an open case and a trailer case")
def _() -> None:
    grammar_contract(read(SNAPSHOT))


@check("a grammar without the trailer case is refused")
def _() -> None:
    rejects(grammar_contract, changed(read(SNAPSHOT), TRAILER_CASE, ""))


@check("the router's switch names every case of TopShelfSnapshot.Link")
def _() -> None:
    router_contract(read(SNAPSHOT), read(ROUTER))


@check("a case added to the link enum is refused until the router names it")
def _() -> None:
    later = changed(read(SNAPSHOT), TRAILER_CASE, TRAILER_CASE + "        case resume(type: String, id: String)\n")
    rejects(router_contract, later, read(ROUTER))


@check("a router that handles a case through a catch-all is refused")
def _() -> None:
    rejects(router_contract, read(SNAPSHOT), changed(read(ROUTER), TRAILER_ARM, "        default:\n"))


@check("a router without the trailer case is refused")
def _() -> None:
    rejects(router_contract, read(SNAPSHOT), changed(read(ROUTER), TRAILER_ARM, "        case let .other(type, id):\n"))


@check("no deeplink log line uses a title id")
def _() -> None:
    log_contract(read(ROUTER))


@check("a deeplink log line that interpolates the id is refused")
def _() -> None:
    rejects(log_contract, changed(read(ROUTER), ROUTER_LOG, ROUTER_LOG.replace('")', ' id=\\(id)")')))


@check("a deeplink log line that reaches the id through a member or by concatenation is refused")
def _() -> None:
    rejects(log_contract, changed(read(ROUTER), ROUTER_LOG, ROUTER_LOG.replace('")', ' \\(link.id)")')))
    rejects(log_contract, changed(read(ROUTER), ROUTER_LOG, ROUTER_LOG.replace('")', ' " + id)')))


@check("a router with no deeplink log line is refused, so the log check cannot pass on nothing")
def _() -> None:
    rejects(log_contract, read(ROUTER).replace('"deeplink"', '"links"'))


# The reader lists no folder and changes nothing on disk

PRUNE = "static func pruneWideArtwork("
DISPLAYABLE = "static func displayable("
WIDE_CHECK = "private static func acceptsWideArtwork("
READER = (
    "static func readResult(from",
    "private static func inspectPayload(from",
    DISPLAYABLE,
    WIDE_CHECK,
    "static func previewVideoURL(",
    "private static func entryType(",
    "private static func isRealDirectory(",
    "private static func isDirectChild(",
)
LISTING = ("contentsOfDirectory", "subpathsOfDirectory", "enumerator", "DirectoryEnumerator", "opendir", "readdir",
           "glob")
CHANGING = ("removeItem", "createDirectory", "createFile", "moveItem", "copyItem", "replaceItem", "replaceItemAt",
            "trashItem", "write", "rename", "unlink", "setAttributes", "createSymbolicLink", "linkItem")


def reader_contract(snapshot: str) -> None:
    """The reader shows only files a row names, and leaves the disk as it found it.

    Listing a folder happens in one place, the app's own prune. The functions on the read path list nothing,
    so a file left in the wide folder that no row names is never shown, and they never repair, move or delete
    what another process wrote.
    """
    code = scan(snapshot, keep_literals=False)
    outside_prune = code.replace(block(code, PRUNE), "", 1)
    for name in LISTING:
        if mentions(outside_prune, name):
            raise ValueError(f"{name} is used outside pruneWideArtwork")
    for anchor in READER:
        body = block(code, anchor)
        for name in LISTING + CHANGING:
            if mentions(body, name):
                raise ValueError(f"the read path uses {name} in {anchor}")


@check("the reader lists no folder and changes nothing on disk")
def _() -> None:
    reader_contract(read(SNAPSHOT))


@check("a wide art check that lists the wide folder is refused")
def _() -> None:
    snapshot = read(SNAPSHOT)
    signature = WIDE_CHECK + "_ wide: String, wideDirectory: URL?) -> Bool {\n"
    listing = "        _ = try? FileManager.default.contentsOfDirectory(atPath: wideDirectory?.path ?? \"\")\n"
    rejects(reader_contract, changed(snapshot, signature, signature + listing))


@check("a reader that repairs or removes what it refuses is refused")
def _() -> None:
    snapshot = read(SNAPSHOT)
    signature = DISPLAYABLE + "_ item: Item, artworkDirectory: URL?, wideDirectory: URL?) -> Item? {\n"
    removal = "        if let wide = item.wide { try? FileManager.default.removeItem(atPath: wide) }\n"
    rejects(reader_contract, changed(snapshot, signature, signature + removal))


# One pure function decides between nothing, rows and a spotlight

PRESENTATION = "static func presentation(for"
DECISION = (
    PRESENTATION,
    "static func spotlightOrder(",
    "private static func rotate(",
    "private static func mixed(",
    "private static func uniqueRows(",
    "static func displayLabels(",
)
OUTSIDE_STATE = ("FileManager", "resourceValues", "attributesOfItem", "fileExists", "Date", "UserDefaults", "Bundle",
                 "ProcessInfo", "URLSession", "containerURL", "readResult", "NotificationCenter", "DispatchQueue",
                 "Task")


def presentation_contract(snapshot: str) -> None:
    """The decision depends on its argument alone.

    The app composes a publication with the same function the extension renders with, so the two agree only
    while it reads no clock, disk, setting or network and starts no work.
    """
    code = scan(snapshot, keep_literals=False)
    for anchor in DECISION:
        body = block(code, anchor)
        for name in OUTSIDE_STATE:
            if mentions(body, name):
                raise ValueError(f"{anchor} reads {name}")
    decision = block(code, PRESENTATION)
    for needed in ("spotlightOrder", "minSpotlightItems", "displayLabels"):
        if not mentions(decision, needed):
            raise ValueError(f"presentation(for:) no longer uses {needed}")


@check("the presentation decision reads nothing but its argument")
def _() -> None:
    presentation_contract(read(SNAPSHOT))


@check("a presentation decision that looks at the disk is refused")
def _() -> None:
    snapshot = read(SNAPSHOT)
    signature = PRESENTATION + " result: ReadResult, visit: Int? = nil) -> Presentation {\n"
    probe = "        if FileManager.default.fileExists(atPath: \"/\") { return .none }\n"
    rejects(presentation_contract, changed(snapshot, signature, signature + probe))


@check("a slot order that depends on the clock is refused")
def _() -> None:
    snapshot = read(SNAPSHOT)
    signature = "static func spotlightOrder(continueWatching: [Item], recommended: [Item]) -> [SpotlightEntry] {\n"
    probe = "        if Date().timeIntervalSince1970 > 0 { return [] }\n"
    rejects(presentation_contract, changed(snapshot, signature, signature + probe))


# The plan: app-side rules that the extension does not compile

PLAN = ROOT / "app/SourcesShared/TopShelfPlan.swift"
PROJECT = ROOT / "app/project.yml"
PARITY = ROOT / "scripts/test-apple-parity-contracts.sh"
PLAN_SOURCE = "app/SourcesShared/TopShelfPlan.swift"
PLAN_TEST = "app/Tests/TopShelfPlanTests.swift"
STORE = ROOT / "app/SourcesTV/TopShelfRecommendationStore.swift"
STORE_SOURCE = "app/SourcesTV/TopShelfRecommendationStore.swift"
PLAN_IMPORTS = ("Foundation", "CryptoKit")
LONG_DASHES = ("\u2013", "\u2014")
PLAN_OUTSIDE_STATE = ("FileManager", "UserDefaults", "Bundle", "ProcessInfo", "URLSession", "NotificationCenter",
                      "DispatchQueue", "Task", "MainActor", "containerURL", "appGroupID", "appGroupSource",
                      "readResult", "writeResult", "writeOutcome")
GATE = "static func gate(_ input: GateInput) -> Gate {\n"
EXTENSION_TARGET = "VortXTopShelf"
EXTENSION_SOURCES = ["SourcesTV/TopShelfExtension/ContentProvider.swift", "SourcesShared/TopShelfSnapshot.swift"]
EXTENSION_CONTRACT_ENTRY = "      - path: SourcesShared/TopShelfSnapshot.swift\n"
SHELF_APP_TARGETS = ("VortXTV", "VortXTVLite")
SHARED_FOLDER = "SourcesShared"
STRICT_FLAGS = ("-strict-concurrency=complete", "-warnings-as-errors")


def plan_contract(plan: str) -> None:
    """The plan is rules and nothing else.

    It decides what may be written into a folder that other apps can sometimes read, so each rule has to be
    provable from its arguments: the file reads no preference, file, bundle or network and starts no work. It
    imports nothing with a user interface, so every Apple target that compiles the shared folder compiles it.
    A long dash it has to match is written as a Unicode escape, never as the character.
    """
    for dash in LONG_DASHES:
        if dash in plan:
            raise ValueError("the plan holds a long dash as a character")
    code = scan(plan, keep_literals=False)
    imports = re.findall(r"^[ \t]*(?:@[A-Za-z_]+[ \t]+)*import[ \t]+([A-Za-z_][A-Za-z0-9_.]*)", code, flags=re.M)
    if "Foundation" not in imports:
        raise ValueError("the plan does not import Foundation")
    for name in imports:
        if name not in PLAN_IMPORTS:
            raise ValueError(f"the plan imports {name}")
    for name in PLAN_OUTSIDE_STATE:
        if mentions(code, name):
            raise ValueError(f"the plan reads {name}")


def yaml_block(text: str, key: str, indent: int) -> str:
    """The lines under the one `key:` line at `indent` spaces, up to the next entry indented no deeper.

    This reads the layout of `app/project.yml` (block style, spaces, one key per line), not YAML in general.
    """
    lines = text.split("\n")
    head = " " * indent + key + ":"
    starts = [i for i, line in enumerate(lines) if line.split(" #")[0].rstrip() == head]
    if len(starts) != 1:
        raise ValueError(f"expected exactly one {key!r} entry at indent {indent}")
    body: List[str] = []
    for line in lines[starts[0] + 1:]:
        stripped = line.strip()
        if stripped and not stripped.startswith("#") and len(line) - len(line.lstrip(" ")) <= indent:
            break
        body.append(line)
    return "\n".join(body)


def target_sources(project: str, target: str) -> List[str]:
    """The source entries of one target, in order: a path, whether written bare or as `path:`."""
    sources = yaml_block(yaml_block(yaml_block(project, "targets", 0), target, 2), "sources", 4)
    entries: List[str] = []
    for line in sources.split("\n"):
        entry = re.match(r"      - (?:path:[ \t]*)?(\S.*)$", line)
        if entry:
            entries.append(entry.group(1).split(" #")[0].strip().strip("\"'"))
    return entries


def targets_contract(project: str) -> None:
    """The extension compiles exactly its two files, and the tvOS apps compile the whole shared folder.

    The plan reaches the writer, Home and Settings through the folder, with no entry of its own to forget.
    The extension lists its sources one by one, so the plan stays out of it for as long as that list is these
    two files.
    """
    extension = target_sources(project, EXTENSION_TARGET)
    if extension != EXTENSION_SOURCES:
        raise ValueError(f"the extension's sources are no longer exactly its two files: {extension}")
    for target in SHELF_APP_TARGETS:
        if SHARED_FOLDER not in target_sources(project, target):
            raise ValueError(f"{target} no longer compiles the shared folder as a whole")


def slice_build(script: str, test: str) -> Tuple[str, str, str]:
    """The one command that compiles `test` as written, the line after it, and the product it names."""
    commands = script.replace("\\\n", "\0").split("\n")
    builds = [i for i, command in enumerate(commands) if test in command]
    if len(builds) != 1:
        raise ValueError(f"expected exactly one command that compiles {test}")
    words = commands[builds[0]].replace("\0", " ").split()
    if "-o" not in words[:-1]:
        raise ValueError(f"the build of {test} names no product")
    following = "".join(commands[builds[0] + 1:builds[0] + 2])
    return commands[builds[0]].replace("\0", "\\\n"), following, words[words.index("-o") + 1]


def plan_build(script: str) -> Tuple[str, str, str]:
    """The one command that compiles the plan test as written, the line after it, and the product it names."""
    return slice_build(script, PLAN_TEST)


def parity_contract(script: str) -> None:
    """The plan's slice test is compiled beside the real sources with the strict flags, and then run.

    The real sources are the snapshot contract, the plan and the store of retained recommendations, which no
    other slice compiles.
    """
    build, following, product = plan_build(script)
    words = build.replace("\\\n", " ").split()
    if words[0] != "swiftc":
        raise ValueError("the plan test is not compiled by swiftc")
    for needed in STRICT_FLAGS + ("app/SourcesShared/TopShelfSnapshot.swift", PLAN_SOURCE, STORE_SOURCE):
        if needed not in words:
            raise ValueError(f"the plan test is compiled without {needed}")
    if following != product:
        raise ValueError("the plan test is compiled but not run straight after")


@check("the plan imports Foundation and CryptoKit only, reads no outside state and holds no long dash")
def _() -> None:
    plan_contract(read(PLAN))


@check("a plan that imports a user interface framework is refused")
def _() -> None:
    plan = read(PLAN)
    for added in ("import UIKit\n", "@preconcurrency import TVServices\n"):
        rejects(plan_contract, changed(plan, "import Foundation\n", "import Foundation\n" + added))


@check("a plan that reads a preference or the process's own group is refused")
def _() -> None:
    plan = read(PLAN)
    opened = " { return Gate(continueWatching: true, recommendations: .all) }\n"
    for probe in ("UserDefaults.standard.bool(forKey: \"shelf\")", "TopShelfSnapshot.appGroupSource == .canonical"):
        rejects(plan_contract, changed(plan, GATE, GATE + "        if " + probe + opened))


@check("a plan that holds a long dash as a character is refused")
def _() -> None:
    for dash in LONG_DASHES:
        rejects(plan_contract, changed(read(PLAN), GATE, GATE + f"        // 2019{dash}2021\n"))


@check("the extension compiles exactly its two files and the tvOS apps compile the whole shared folder")
def _() -> None:
    targets_contract(read(PROJECT))


@check("an extension that also compiles the plan is refused")
def _() -> None:
    project = read(PROJECT)
    added = EXTENSION_CONTRACT_ENTRY + "      - path: SourcesShared/TopShelfPlan.swift\n"
    rejects(targets_contract, changed(project, EXTENSION_CONTRACT_ENTRY, added))


@check("a tvOS app that lists shared files one by one is refused")
def _() -> None:
    project = read(PROJECT)
    for target in SHELF_APP_TARGETS:
        sources = yaml_block(yaml_block(project, "targets", 0), target, 2)
        folder = "      - path: " + SHARED_FOLDER + "\n"
        listed = changed(sources, folder, folder.replace("\n", "/TopShelfSnapshot.swift\n"))
        rejects(targets_contract, changed(project, sources, listed))


@check("the plan test is compiled with the strict flags beside the real sources and run")
def _() -> None:
    parity_contract(read(PARITY))


@check("a plan test that is compiled without a strict flag, without the plan or the store, or never run is refused")
def _() -> None:
    script = read(PARITY)
    build, _, product = plan_build(script)
    for dropped in STRICT_FLAGS + (PLAN_SOURCE, STORE_SOURCE):
        rejects(parity_contract, changed(script, build, changed(build, dropped + " ", "")))
    run = build + "\n" + product + "\n"
    rejects(parity_contract, changed(script, run, build + "\n"))
    rejects(parity_contract, changed(script, run, build + "\n: " + product + "\n"))


# The recommended titles for a group other apps can read

COMMON_LIST = "private static func commonList(from catalogs: [RecommendationCandidate], currentYear: Int)"
SELECT = "static func select("
COMMON_ARM = "case .common:"
ALL_ARM = "case .all:"
COMMON_CALL = "let titles = commonList(from: catalogs, currentYear: currentYear)\n"
COMMON_ARTWORK = "poster: derived, background: nil,"
RECOMMENDED_MARK = "    // MARK: Recommended titles\n"
VIEWER_INPUTS = ("forYou", "forYouAllowed", "continueWatching", "watchedIDs", "inProgress")
OWN_ARTWORK = re.compile(r"\.\s*(?:poster|background)(?![A-Za-z0-9_])")
STATIC_VARIABLE = re.compile(r"(?<![A-Za-z0-9_])static\s+var(?![A-Za-z0-9_])")


def common_list_contract(plan: str) -> None:
    """The common list is built from the built-in catalog list and the year, and from nothing else.

    A signer group's folder can be read by other apps, so the recommended titles written there have to be the
    same for every viewer. The function that builds them is handed exactly two values, and the scope that
    leads to it reads no other argument of the selection, so what a viewer has watched, is part-way through
    or is interested in cannot reach the list. It reads no poster or background that came with a candidate.
    The plan holds no static variable through which any of that could arrive from the side.
    """
    code = scan(plan, keep_literals=False)
    if STATIC_VARIABLE.search(code):
        raise ValueError("the plan holds a static variable")
    body = block(code, COMMON_LIST)
    for name in VIEWER_INPUTS:
        if mentions(body, name):
            raise ValueError(f"the common list reads {name}")
    if OWN_ARTWORK.search(body):
        raise ValueError("the common list reads artwork that came with a candidate")
    selection = block(code, SELECT)
    if selection.count(COMMON_ARM) != 1 or selection.count(ALL_ARM) != 1:
        raise ValueError("expected the selection to switch over the common scope and the all scope once each")
    arm = selection[selection.index(COMMON_ARM):selection.index(ALL_ARM)]
    if not mentions(arm, "commonList"):
        raise ValueError("the common scope does not take its titles from commonList")
    for name in VIEWER_INPUTS:
        if mentions(arm, name):
            raise ValueError(f"the common scope reads {name}")


@check("the common list is built from the catalog list and the year alone")
def _() -> None:
    common_list_contract(read(PLAN))


@check("a common list that is handed the watched ids, or filtered by them afterwards, is refused")
def _() -> None:
    plan = read(PLAN)
    handed = COMMON_LIST.replace("currentYear: Int", "watchedIDs: Set<String>, currentYear: Int")
    rejects(common_list_contract, changed(plan, COMMON_LIST, handed))
    filtered = COMMON_CALL.replace("\n", ".filter { !watchedIDs.contains($0.id) }\n")
    rejects(common_list_contract, changed(plan, COMMON_CALL, filtered))


@check("a common scope that reads For You or the Continue Watching part is refused")
def _() -> None:
    plan = read(PLAN)
    for source in ("forYou.isEmpty ? catalogs : forYou",
                   "catalogs.filter { c in !continueWatching.contains { $0.id == c.id } }"):
        other = COMMON_CALL.replace("from: catalogs", "from: " + source)
        rejects(common_list_contract, changed(plan, COMMON_CALL, other))


@check("a common scope that does not take its titles from the common list is refused")
def _() -> None:
    plan = read(PLAN)
    rejects(common_list_contract, changed(plan, COMMON_CALL, "let titles = Array(catalogs.prefix(8))\n"))


@check("a common list that keeps a candidate's own poster or background is refused")
def _() -> None:
    plan = read(PLAN)
    for kept in ("poster: candidate.poster ?? derived, background: nil,",
                 "poster: derived, background: candidate.background,"):
        rejects(common_list_contract, changed(plan, COMMON_ARTWORK, kept))


@check("a plan that keeps a static variable is refused")
def _() -> None:
    plan = read(PLAN)
    kept = "    static var lastWatched: Set<String> = []\n\n"
    rejects(common_list_contract, changed(plan, RECOMMENDED_MARK, kept + RECOMMENDED_MARK))


# The wide images of a spotlight: which addresses are asked, and which are remembered as failed

WIDE_CANDIDATES = "static func wideCandidates("
WIDE_SWITCH = "switch (scope, source)"
COMMON_WIDE = "case (.common, .catalogs): offered = [derived]\n"
FOR_YOU_WIDE = "case (.all, .forYou): offered = [routeHint, supplied]\n"
OWN_ADDRESSES = ("supplied", "routeHint", "poster")
FAILED_LIST = "static func entersFailedList("
REFUSED = "case .refusedStatus, .refusedType, .refusedShape, .refusedSize: return true\n"
NOT_REFUSED = "case .accepted, .transportError, .cancelled, .budgetEnded, .notReached: return false\n"
REFUSALS = ("refusedStatus", "refusedType", "refusedShape", "refusedSize")
OTHER_ENDS = ("accepted", "transportError", "cancelled", "budgetEnded", "notReached")
CASE = re.compile(r"(?<![A-Za-z0-9_])case(?![A-Za-z0-9_])")


def wide_candidates_contract(plan: str) -> None:
    """The common scope asks a wide image from the id-derived address alone, and For You never from it.

    A request for wide art tells a host which title it is for. In the common scope every viewer has to ask for
    the same things, so an arm of that scope reads no address that came with a title or from the viewer's own
    focus. A For You title was chosen from the viewer's interests, so no For You arm reads the address that is
    built from its id.
    """
    code = scan(plan, keep_literals=False)
    arms = CASE.split(block(block(code, WIDE_CANDIDATES), WIDE_SWITCH))[1:]
    checked = set()
    for arm in arms:
        pattern, _, offered = arm.partition(":")
        if ".common" in pattern:
            for name in OWN_ADDRESSES:
                if mentions(offered, name):
                    raise ValueError(f"a slot of the common scope is offered {name}")
            if mentions(offered, "derived"):
                checked.add("common")
        if ".forYou" in pattern:
            if mentions(offered, "derived"):
                raise ValueError("a For You slot is offered the id-derived address")
            if mentions(offered, "routeHint"):
                checked.add("forYou")
    if checked != {"common", "forYou"}:
        raise ValueError("found no arm that offers the common scope its address, or none that offers For You its own")


def failed_list_contract(plan: str) -> None:
    """Every way a fetch can end is put on one side by name, and only the four refusals are remembered.

    An address on the failed list is not asked again for a while. A fetch that died while the device was
    offline says nothing about the image, so it must never land there, and an end added later must not land
    there by default: the switch has no catch-all and names each end exactly once.
    """
    body = block(scan(plan, keep_literals=False), FAILED_LIST)
    if mentions(body, "default"):
        raise ValueError("entersFailedList classifies an end through a catch-all")
    for end in REFUSALS + OTHER_ENDS:
        if len(re.findall(rf"\.{end}(?![A-Za-z0-9_])", body)) != 1:
            raise ValueError(f"entersFailedList does not name {end} exactly once")
    remembered = [arm.partition(":")[0] for arm in CASE.split(body)[1:] if mentions(arm, "true")]
    if len(remembered) != 1 or sorted(re.findall(r"\.([A-Za-z]+)", remembered[0])) != sorted(REFUSALS):
        raise ValueError("the failed list is entered by something other than the four refusals")


@check("the common scope asks wide art from the id-derived address alone, and For You never from it")
def _() -> None:
    wide_candidates_contract(read(PLAN))


@check("a common scope that also asks an address that came with the title is refused")
def _() -> None:
    plan = read(PLAN)
    for own in ("[derived, supplied]", "[derived, routeHint]", "[derived, poster]"):
        rejects(wide_candidates_contract, changed(plan, COMMON_WIDE, COMMON_WIDE.replace("[derived]", own)))


@check("a For You slot that asks the id-derived address is refused")
def _() -> None:
    plan = read(PLAN)
    for own in ("[routeHint, supplied, derived]", "[routeHint ?? derived, supplied]"):
        asked = FOR_YOU_WIDE.replace("[routeHint, supplied]", own)
        rejects(wide_candidates_contract, changed(plan, FOR_YOU_WIDE, asked))


@check("wide candidates with no arm for the common scope are refused, so the check cannot pass on nothing")
def _() -> None:
    plan = read(PLAN)
    rejects(wide_candidates_contract, changed(plan, COMMON_WIDE, "case (_, .catalogs): offered = [derived]\n"))
    rejects(wide_candidates_contract, changed(plan, WIDE_SWITCH, "switch (source, scope)"))


@check("the failed list names every end of a fetch and is entered by the four refusals only")
def _() -> None:
    failed_list_contract(read(PLAN))


@check("a failed list with a catch-all is refused")
def _() -> None:
    plan = read(PLAN)
    rejects(failed_list_contract, changed(plan, NOT_REFUSED, "default: return false\n"))
    rejects(failed_list_contract, changed(plan, REFUSED, "default: return true\n"))


@check("a failed list that remembers an end which is not a refusal, such as a transport error, is refused")
def _() -> None:
    plan = read(PLAN)
    for end in OTHER_ENDS:
        others = ", ".join("." + other for other in OTHER_ENDS if other != end)
        moved = changed(plan, REFUSED, REFUSED.replace(".refusedSize:", f".refusedSize, .{end}:"))
        rejects(failed_list_contract, changed(moved, NOT_REFUSED, f"case {others}: return false\n"))


# The layout of a publication is the extension's own decision

LAYOUT = "static func layout("
COMPOSE = "static func compose("
ASKED = "if case .spotlight = TopShelfSnapshot.presentation(for: asked) { return (.spotlight, .spotlight) }\n"
DECIDED = "let decided = layout(requested: requested, remoteSpotlightOn: remoteSpotlightOn,\n"
SPOTLIGHT_THRESHOLDS = ("minSpotlightItems", "maxSpotlightItems")
LAYOUT_CALL = re.compile(r"(?<![A-Za-z0-9_.])layout\(")


def layout_contract(plan: str) -> None:
    """The app asks for a spotlight by asking the function the extension renders with.

    If the app kept its own copy of that rule the two could drift, and the app would ask for a spotlight the
    extension turns into rows, or settle for rows over images that already make a spotlight. So `layout` calls
    `presentation(for:)`, the plan uses neither threshold of the spotlight itself, and `compose` takes the
    layout it writes from `layout`.
    """
    code = scan(plan, keep_literals=False)
    if not mentions(block(code, LAYOUT), "presentation"):
        raise ValueError("layout no longer asks presentation(for:)")
    for threshold in SPOTLIGHT_THRESHOLDS:
        if mentions(code, threshold):
            raise ValueError(f"the plan applies {threshold} itself")
    if not LAYOUT_CALL.search(block(code, COMPOSE)):
        raise ValueError("compose no longer takes its layout from layout")


@check("the layout is decided by presentation(for:), and compose takes it from layout")
def _() -> None:
    layout_contract(read(PLAN))


@check("a layout that counts wide images itself is refused")
def _() -> None:
    plan = read(PLAN)
    counted = "if content.items.count + content.recommended.count >= 3 { return (.spotlight, .spotlight) }\n"
    rejects(layout_contract, changed(plan, ASKED, counted))
    early = "if content.items.count < TopShelfSnapshot.minSpotlightItems { return (.rows, .belowMinimum) }\n        "
    rejects(layout_contract, changed(plan, ASKED, early + ASKED))


@check("a compose that decides its own layout is refused")
def _() -> None:
    plan = read(PLAN)
    rejects(layout_contract, changed(plan, DECIDED, DECIDED.replace("layout(", "ownLayout(")))


# The recommendations retained between launches

RESOLVE = "static func resolve("
RESOLVE_HELPERS = ("private static func usableCopy(", "private static func list(")
RESOLVE_INPUTS = "catalogs: Freshness, retained: RetainedRecommendations?, profileID: String,\n"
RESOLVE_FIRST = "let first = list(forYou, retained: kept?.forYou ?? [])\n"
RESOLVE_KEPT = "let kept = usableCopy(retained, profileID: profileID, now: now)\n"
DECIDING = ("scope", "RecommendationScope", "select", "isListable", "hasValidAction", "watchedIDs", "excluding",
            "continueWatching", "forYouAllowed", "catalogsAllowed", "Gate", "GateInput", "isKids")
CLOCK_READS = (
    re.compile(r"(?<![A-Za-z0-9_])Date\s*\(\s*\)"),
    re.compile(r"\.\s*now(?![A-Za-z0-9_])"),
    re.compile(r"(?<![A-Za-z0-9_])(?:timeIntervalSinceNow|CFAbsoluteTimeGetCurrent|DispatchTime|ContinuousClock"
               r"|SuspendingClock|Calendar|TimeZone)(?![A-Za-z0-9_])"),
)
STORE_FOLDER = "FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first"
STORE_OUTSIDE = ("containerURL", "forSecurityApplicationGroupIdentifier", "appGroupID", "appGroupSource",
                 "TopShelfSnapshot", "UserDefaults", "NSUbiquitousKeyValueStore", "URLSession")
OTHER_FOLDERS = ("documentDirectory", "applicationSupportDirectory", "libraryDirectory", "temporaryDirectory",
                 "NSTemporaryDirectory", "NSHomeDirectory", "homeDirectoryForCurrentUser")
IMPORTS = re.compile(r"^[ \t]*(?:@[A-Za-z_]+[ \t]+)*import[ \t]+([A-Za-z_][A-Za-z0-9_.]*)", flags=re.M)


def resolve_contract(plan: str) -> None:
    """`resolve` only chooses lists: it is handed nothing, and reads nothing, that decides what may be shown.

    A retained copy can be a week old, from before the profile became Kids, hid a rail or moved to a folder
    other apps can read. It is safe to use only because every list `resolve` returns is filtered again by
    `select` under today's rules. That holds for as long as `resolve` cannot filter: it takes no scope and
    its body, and the two helpers it calls, name no rule of the selection or the gate.
    """
    code = scan(plan, keep_literals=False)
    body = block(code, RESOLVE)
    start = code.index(RESOLVE)
    text = code[start:code.index("{", start)] + body
    for helper in RESOLVE_HELPERS:
        if helper.split("func ")[1] not in body:
            raise ValueError(f"resolve no longer calls {helper}")
        text += block(code, helper)
    for name in DECIDING:
        if mentions(text, name):
            raise ValueError(f"resolve reads {name}")


def clock_contract(plan: str) -> None:
    """The plan never reads the clock: the moment a rule needs is one of its arguments.

    The seven days a retained copy may be used and the cooldown of the wide-art pass are both measured from
    values the caller passes in, so one slice test can stand at any moment it likes and the same inputs always
    give the same publication.
    """
    code = scan(plan, keep_literals=False)
    for reading in CLOCK_READS:
        found = reading.search(code)
        if found:
            raise ValueError(f"the plan reads the clock: {found.group(0)}")


def store_contract(store: str) -> None:
    """The retained recommendations stay in the app's own cache folder.

    They are what a viewer was recommended, so they must never be written where another app can read: the
    store names one folder, the cache folder of the app itself, and no App Group, shared container, preference
    store or network. It imports Foundation alone, so the plan's slice test can compile it.
    """
    code = scan(store, keep_literals=False)
    if IMPORTS.findall(code) != ["Foundation"]:
        raise ValueError("the store imports something other than Foundation")
    for name in STORE_OUTSIDE + OTHER_FOLDERS:
        if mentions(code, name):
            raise ValueError(f"the store reaches {name}")
    if "group." in scan(store, keep_literals=True):
        raise ValueError("the store names an App Group")
    if code.count("FileManager.default.urls(") != 1 or not mentions(code, "cachesDirectory"):
        raise ValueError("the store no longer takes its folder from the one cache folder lookup")


@check("resolve takes no scope and names no rule of the selection or the gate")
def _() -> None:
    resolve_contract(read(PLAN))


@check("a resolve that is handed the scope is refused")
def _() -> None:
    plan = read(PLAN)
    handed = RESOLVE_INPUTS.replace("profileID: String,", "profileID: String, scope: RecommendationScope,")
    rejects(resolve_contract, changed(plan, RESOLVE_INPUTS, handed))


@check("a resolve that filters a retained list itself, in its body or in a helper, is refused")
def _() -> None:
    plan = read(PLAN)
    filtered = RESOLVE_FIRST.replace("kept?.forYou ?? []", "(kept?.forYou ?? []).filter { isListable($0) }")
    rejects(resolve_contract, changed(plan, RESOLVE_FIRST, filtered))
    helper = "case .pending: return (retained, false)\n"
    inside = helper.replace("(retained,", "(retained.filter { isListable($0) },")
    rejects(resolve_contract, changed(plan, helper, inside))


@check("a resolve that no longer goes through its checked helpers is refused")
def _() -> None:
    plan = read(PLAN)
    rejects(resolve_contract, changed(plan, RESOLVE_KEPT, "let kept = retained\n"))


@check("the plan never reads the clock")
def _() -> None:
    clock_contract(read(PLAN))


@check("a plan that asks for the current moment itself is refused")
def _() -> None:
    plan = read(PLAN)
    moments = ("Date()", "Date.now", ".now", "Date(timeIntervalSinceNow: 0)", "Calendar.current.startOfDay(for: now)")
    for moment in moments:
        asked = RESOLVE_KEPT.replace("now: now", "now: " + moment)
        rejects(clock_contract, changed(plan, RESOLVE_KEPT, asked))


@check("the store keeps its one file in the app's own cache folder and reaches no group, preference or network")
def _() -> None:
    store_contract(read(STORE))


@check("a store that writes into an App Group container is refused")
def _() -> None:
    store = read(STORE)
    container = 'FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.0123456789abcdef.1")'
    rejects(store_contract, changed(store, STORE_FOLDER, container))
    beside = STORE_FOLDER + '?.appendingPathComponent("../../../Shared/AppGroup/group.0123456789abcdef.2")'
    rejects(store_contract, changed(store, STORE_FOLDER, beside))
    shared = "TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: FileManager.default.temporaryDirectory)"
    rejects(store_contract, changed(store, STORE_FOLDER, shared))


@check("a store that uses another folder, a path of its own, a preference or another framework is refused")
def _() -> None:
    store = read(STORE)
    for folder in (".documentDirectory", ".applicationSupportDirectory"):
        rejects(store_contract, changed(store, STORE_FOLDER, STORE_FOLDER.replace(".cachesDirectory", folder)))
    preference = "        UserDefaults.standard.set(fileName, forKey: fileName)\n"
    opening = "    private static func cacheDirectory() -> URL? {\n"
    rejects(store_contract, changed(store, opening, opening + preference))
    rejects(store_contract, changed(store, "import Foundation\n", "import Foundation\nimport TVServices\n"))
    rejects(store_contract, changed(store, STORE_FOLDER, 'URL(fileURLWithPath: "/var/tmp")'))


# The extension: one synchronous map from the presentation to what the system draws

PROVIDER = ROOT / "app/SourcesTV/TopShelfExtension/ContentProvider.swift"
LOAD = "override func loadTopShelfContent("
CAROUSEL_ITEM = "private func carouselItem("
SECTIONED_ITEM = "private func sectionedItem("
KIND_SWITCH = "switch entry.kind"
PRESENTATION_CALL = re.compile(r"TopShelfSnapshot\.presentation\(\s*for:")
HANDLER_CALL = re.compile(r"(?<![A-Za-z0-9_.])completionHandler\(")
HOPS = ("Task", "DispatchQueue", "OperationQueue", "Thread", "RunLoop", "Timer", "MainActor", "await", "async",
        "detached", "asyncAfter", "DispatchGroup", "DispatchSemaphore", "DispatchWorkItem", "NotificationCenter",
        "withCheckedContinuation", "withUnsafeContinuation", "performSelector")
EARLY_EXITS = ("return", "throw", "try", "guard", "fatalError", "preconditionFailure", "exit", "abort")
NEVER_SET = ("cinemagraphURL", "mediaOptions", "namedAttributes", "duration", "creationDate",
             "expirationDate")
NEVER_USED = ("URLSession", "UserDefaults")
CAROUSEL = re.compile(r"TVTopShelfCarouselContent\(")
ACTIONS = re.compile(r"TVTopShelfCarouselContent\(\s*style:\s*\.actions\s*,\s*items:")
SECTIONED = re.compile(r"TVTopShelfSectionedContent\(\s*sections:")
OPEN_ACTION = re.compile(r"let open = ([^\n]*)")
DISPLAY_OPEN = re.compile(r"\.displayAction\s*=\s*open(?![A-Za-z0-9_])")
PLAY_OPEN = re.compile(r"\.playAction\s*=\s*open(?![A-Za-z0-9_])")
PLAY_TRAILER = re.compile(r"\.playAction\s*=\s*TopShelfSnapshot\.trailerURL\(")
EXTENSION_IMPORTS = ("Foundation", "TVServices", "os")
PROVIDER_LOG = re.compile(r"(?<![A-Za-z0-9_])log\.[A-Za-z]+\(")
OTHER_LOGS = ("print", "debugPrint", "dump", "NSLog", "os_log")
LOG_LAYOUT = "layout=\\(rendered.shown.rawValue,"
LOG_RECOMMENDED = "rec=\\(rendered.recommended,"
LOG_NAMES = ("Self", "log", "info", "privacy", "public", "result", "status", "rawValue", "rendered", "shown",
             "continueWatching", "recommended", "output", "TopShelfSnapshot", "appGroupSource",
             "appGroupResolutionSource", "appGroupResolutionDecision", "appGroupCandidateCount")
SHOWN_WORDS = "private enum Shown: String"
WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")

LOAD_START = "        let result = TopShelfSnapshot.readResult()\n"
LOAD_RENDER = "let rendered = render(TopShelfSnapshot.presentation(for: result, visit: Int.random(in: 0...Int.max)))\n"
LOAD_END = "        completionHandler(rendered.content)\n"
SLOT_GENRE = "        shelf.genre = item.genre\n"
SLOT_DISPLAY = "        shelf.displayAction = open\n"
SLOT_RESUME = "            shelf.playAction = open\n"
SLOT_TRAILER = ("            shelf.playAction = TopShelfSnapshot.trailerURL(type: item.type, id: item.id)"
                ".map(TVTopShelfAction.init)\n")
SLOT_IMAGE = "if let wide = item.wide, let url = URL(string: wide) {\n"
POSTER_PLAY = "        shelf.playAction = open      // play/pause pressed while focused\n"
STYLE = "TVTopShelfCarouselContent(style: .actions,"
PROVIDER_IMPORT = "import TVServices\n"


def uses(code: str, name: str) -> int:
    """How often `name` stands in `code` as a whole word, so `playAction` is not counted inside `displayAction`."""
    return len(re.findall(rf"(?<![A-Za-z0-9_]){re.escape(name)}(?![A-Za-z0-9_])", code))


def callback_contract(provider: str) -> None:
    """The provider asks the shared decision once and answers the system once, in the same call.

    What is shown is decided by `presentation(for:)`, the function the app composes with, so the two cannot
    disagree. The system waits for the callback and shows its static image if none comes, so the callback is
    the last statement of the entry point, stands in no branch or closure, has no way out before it, and is
    named nowhere else: it is never stored, passed on or captured. Nothing in the file starts a task or
    crosses to another queue, because the content it hands over may not cross one.
    """
    code = scan(provider, keep_literals=False)
    if len(PRESENTATION_CALL.findall(code)) != 1:
        raise ValueError("the provider does not ask presentation(for:) exactly once")
    for name in HOPS:
        if mentions(code, name):
            raise ValueError(f"the provider uses {name}")
    body = block(code, LOAD)
    calls = [match.start() for match in HANDLER_CALL.finditer(body)]
    if len(calls) != 1:
        raise ValueError("the entry point does not call the completion handler exactly once")
    before = body[:calls[0]]
    if before.count("{") != before.count("}"):
        raise ValueError("the completion handler is called inside a branch or a closure")
    if body[closing(body, body.index("(", calls[0]), "()") + 1:].strip():
        raise ValueError("the completion handler call is not the last statement of the entry point")
    for name in EARLY_EXITS:
        if mentions(body, name):
            raise ValueError(f"the entry point can leave through {name} before it calls back")
    if uses(code, "completionHandler") != 2:
        raise ValueError("the completion handler is named somewhere other than its parameter and its one call")


def rendering_contract(provider: str) -> None:
    """A spotlight is the actions carousel over still art, and rows are sectioned content.

    Each carousel item keeps its wide art. Only the private, local preview reader can supply video.
    The provider reads no preference and opens no connection. Rows keep posters first and fit validated
    fallback art to its own shape.
    """
    code = scan(provider, keep_literals=False)
    for name in NEVER_SET + NEVER_USED:
        if mentions(code, name):
            raise ValueError(f"the provider uses {name}")
    if len(CAROUSEL.findall(code)) != 1 or len(ACTIONS.findall(code)) != 1:
        raise ValueError("the provider does not build exactly one carousel, in the actions style")
    if len(SECTIONED.findall(code)) != 1:
        raise ValueError("the provider does not build exactly one sectioned content")
    slot = block(code, CAROUSEL_ITEM)
    poster = block(code, SECTIONED_ITEM)
    expected = "if item.preview != nil { shelf.previewVideoURL = TopShelfSnapshot.previewVideoURL(for: item) }"
    if squeeze(slot).count(expected) != 1 or uses(code, "previewVideoURL") != 2:
        raise ValueError("only one local, checked preview may be handed to the carousel item")
    if not mentions(slot, "setImageURL") or not mentions(slot, "wide") or mentions(slot, "poster"):
        raise ValueError("a spotlight item does not take its image from the wide file alone")
    for mapping in ("switch item.rowArtwork",
                    "case let .poster(url): shelf.imageShape = .poster image = url",
                    "case let .landscape(url): shelf.imageShape = .hdtv image = url",
                    "case nil: image = nil"):
        if squeeze(poster).count(mapping) != 1:
            raise ValueError("sectioned rows must use the validated artwork and its matching shape")
    for scale in ("screenScale1x", "screenScale2x"):
        if squeeze(poster).count(f"shelf.setImageURL(url, for: .{scale})") != 1:
            raise ValueError("each scale uses the selected row image")
    if "item.wide" in poster or "item.poster" in poster:
        raise ValueError("an unchecked row image bypassed the artwork decision")


def actions_contract(provider: str) -> None:
    """Every spotlight item opens its title page from More Info, and only a recommended one plays a trailer.

    The display action of every slot is the open link. The play action is chosen by the part the slot came
    from, in a switch with one arm for each kind and no catch-all: the open link for a title in progress, the
    trailer link for a recommended one. A poster in rows carries the open link for both actions. The trailer
    link is built in that one arm and nowhere else in the extension.
    """
    code = scan(provider, keep_literals=False)
    slot = block(code, CAROUSEL_ITEM)
    kinds = block(slot, KIND_SWITCH)
    outside = slot.replace(kinds, "", 1)
    built = OPEN_ACTION.findall(outside)
    if len(built) != 1 or not mentions(built[0], "openURL") or mentions(built[0], "trailerURL"):
        raise ValueError("a spotlight item does not build its open action from openURL")
    if len(DISPLAY_OPEN.findall(outside)) != 1 or uses(slot, "displayAction") != 1:
        raise ValueError("a spotlight item's display action is not the open link, set once for every kind")
    if mentions(outside, "playAction") or mentions(outside, "trailerURL"):
        raise ValueError("a spotlight item's play action is set outside the switch over its kind")
    if mentions(kinds, "default") or "@unknown" in kinds:
        raise ValueError("the switch over a slot's kind has a catch-all")
    seen: List[str] = []
    for arm in CASE.split(kinds)[1:]:
        pattern, _, statements = arm.partition(":")
        named = re.findall(r"\.([A-Za-z]+)", pattern)
        if named == ["continueWatching"]:
            if len(PLAY_OPEN.findall(statements)) != 1 or mentions(statements, "trailerURL"):
                raise ValueError("a title in progress does not play through the open link")
        elif named == ["recommended"]:
            if (len(PLAY_TRAILER.findall(statements)) != 1 or mentions(statements, "open")
                    or mentions(statements, "openURL")):
                raise ValueError("a recommended title does not play through the trailer link")
        else:
            raise ValueError(f"an arm of the switch over a slot's kind names {named}")
        if uses(statements, "playAction") != 1:
            raise ValueError("an arm sets the play action more than once")
        seen += named
    if sorted(seen) != ["continueWatching", "recommended"]:
        raise ValueError("the switch over a slot's kind does not have one arm for each kind")
    poster = block(code, SECTIONED_ITEM)
    opened = OPEN_ACTION.findall(poster)
    if len(opened) != 1 or not mentions(opened[0], "openURL"):
        raise ValueError("a poster in rows does not build its open action from openURL")
    if len(DISPLAY_OPEN.findall(poster)) != 1 or len(PLAY_OPEN.findall(poster)) != 1:
        raise ValueError("a poster in rows does not carry the open link for both actions")
    if uses(poster, "displayAction") != 1 or uses(poster, "playAction") != 1:
        raise ValueError("a poster in rows sets an action more than once")
    if uses(code, "trailerURL") != 1:
        raise ValueError("the trailer link is built somewhere other than the one arm for a recommended title")


def extension_imports_contract(source: str) -> None:
    """A file the extension compiles imports Foundation, TVServices and os, and nothing else.

    The extension runs in its own small process on the system's schedule. A user interface, image or network
    framework there would be work it must never do.
    """
    imports = IMPORTS.findall(scan(source, keep_literals=False))
    if not imports:
        raise ValueError("found no import to check")
    for name in imports:
        if name not in EXTENSION_IMPORTS:
            raise ValueError(f"a file of the extension imports {name}")


def provider_log_contract(provider: str) -> None:
    """The provider logs one line of closed words and bounded counts, and nothing that names a title.

    The line says which layout was handed to the system and how many titles of each part it held. Every name
    used inside it is on a short list of statuses, counts and group classes, so no title, id, address or path
    can be written, and the layout word comes from an enum whose cases are the only words there are.
    """
    code = scan(provider, keep_literals=False)
    for name in OTHER_LOGS:
        if mentions(code, name):
            raise ValueError(f"the provider logs through {name}")
    if SHOWN_WORDS not in code:
        raise ValueError("the layout word is no longer a case of the closed enum")
    text = scan(provider, keep_literals=True)
    calls = [match.start() for match in PROVIDER_LOG.finditer(text)]
    if len(calls) != 1:
        raise ValueError("expected exactly one log line in the provider")
    statement = text[calls[0]:closing(text, text.index("(", calls[0]), "()") + 1]
    for field in (LOG_LAYOUT, LOG_RECOMMENDED):
        if field not in statement:
            raise ValueError(f"the log line has no {field.split('=')[0]}= field of the expected value")
    for name in WORD.findall(scan(statement, keep_literals=False)):
        if name not in LOG_NAMES:
            raise ValueError(f"the log line uses {name}")


@check("the provider asks presentation(for:) and calls back exactly once, last, with no task or queue hop")
def _() -> None:
    callback_contract(read(PROVIDER))


@check("a provider that decides the layout itself is refused")
def _() -> None:
    own = "let rendered = render(result.items.isEmpty ? .none : .spotlight([]))\n"
    rejects(callback_contract, changed(read(PROVIDER), LOAD_RENDER, own))


@check("a provider that can leave before it calls back is refused")
def _() -> None:
    provider = read(PROVIDER)
    for leave in ("        guard result.status == .ready else { return }\n",
                  "        if result.items.isEmpty { return }\n"):
        rejects(callback_contract, changed(provider, LOAD_START, LOAD_START + leave))


@check("a provider that calls back twice, or only inside a branch, is refused")
def _() -> None:
    provider = read(PROVIDER)
    rejects(callback_contract, changed(provider, LOAD_END, LOAD_END + LOAD_END))
    early = "        if rendered.content == nil { completionHandler(nil) }\n"
    rejects(callback_contract, changed(provider, LOAD_END, early + LOAD_END))
    branch = "        if rendered.content != nil {\n    " + LOAD_END + "        }\n"
    rejects(callback_contract, changed(provider, LOAD_END, branch))


@check("a provider that calls back from a task or another queue, or keeps the handler, is refused")
def _() -> None:
    provider = read(PROVIDER)
    for hop in ("        Task { completionHandler(rendered.content) }\n",
                "        DispatchQueue.main.async { completionHandler(rendered.content) }\n",
                "        OperationQueue.main.addOperation { completionHandler(rendered.content) }\n"):
        rejects(callback_contract, changed(provider, LOAD_END, hop))
    kept = "        let later = completionHandler\n"
    rejects(callback_contract, changed(provider, LOAD_END, kept + LOAD_END))


@check("a provider that does other work after it called back is refused")
def _() -> None:
    after = LOAD_END + "        _ = TopShelfSnapshot.readResult()\n"
    rejects(callback_contract, changed(read(PROVIDER), LOAD_END, after))


@check("the actions carousel uses only verified previews and keeps branded stills and row posters")
def _() -> None:
    rendering_contract(read(PROVIDER))


@check("a missing, unchecked or duplicate preview and unsupported carousel claims are refused")
def _() -> None:
    provider = read(PROVIDER)
    preview = "            shelf.previewVideoURL = TopShelfSnapshot.previewVideoURL(for: item)\n"
    for bad in ("", preview * 2, "            shelf.previewVideoURL = URL(string: item.wide ?? \"\")\n"):
        rejects(rendering_contract, changed(provider, preview, bad))
    values = {"cinemagraphURL": "nil", "mediaOptions": "[.videoResolutionHD]",
              "namedAttributes": "[]", "duration": "0", "creationDate": "nil", "expirationDate": "nil"}
    if sorted(values) != sorted(NEVER_SET):
        raise ValueError("the broken copies no longer cover every field the provider must not set")
    for name, value in values.items():
        rejects(rendering_contract, changed(provider, SLOT_GENRE, SLOT_GENRE + f"        shelf.{name} = {value}\n"))


@check("a provider that reads a preference or opens a session is refused")
def _() -> None:
    provider = read(PROVIDER)
    for probe in ("        _ = UserDefaults.standard.bool(forKey: \"shelf\")\n", "        _ = URLSession.shared\n"):
        rejects(rendering_contract, changed(provider, LOAD_START, LOAD_START + probe))


@check("a carousel in the details style, or a second carousel, is refused")
def _() -> None:
    provider = read(PROVIDER)
    rejects(rendering_contract, changed(provider, STYLE, STYLE.replace(".actions", ".details")))
    second = "        _ = TVTopShelfCarouselContent(style: .actions, items: [])\n"
    rejects(rendering_contract, changed(provider, LOAD_START, LOAD_START + second))


@check("landscape fallback must use row artwork and cannot masquerade as a poster")
def _() -> None:
    provider = read(PROVIDER)
    rejects(rendering_contract, changed(provider, "shelf.imageShape = .hdtv", "shelf.imageShape = .poster"))
    rejects(rendering_contract, changed(provider, "switch item.rowArtwork", "switch item.wide"))


@check("a swap between poster and landscape shapes is refused")
def _() -> None:
    provider = changed(read(PROVIDER), "shelf.imageShape = .poster", "shelf.imageShape = .replacement")
    provider = changed(provider, "shelf.imageShape = .hdtv", "shelf.imageShape = .poster")
    rejects(rendering_contract, changed(provider, "shelf.imageShape = .replacement", "shelf.imageShape = .hdtv"))


@check("a landscape branch that loses the chosen image is refused")
def _() -> None:
    assignment = "shelf.imageShape = .hdtv\n            image = url"
    rejects(rendering_contract, changed(read(PROVIDER), assignment, assignment.replace("image = url", "image = nil")))


@check("a spotlight item that shows a poster, or falls back to one, is refused")
def _() -> None:
    provider = read(PROVIDER)
    rejects(rendering_contract, changed(provider, SLOT_IMAGE, SLOT_IMAGE.replace("wide", "poster")))
    fallback = SLOT_IMAGE.replace("item.wide", "item.wide ?? item.poster")
    rejects(rendering_contract, changed(provider, SLOT_IMAGE, fallback))


@check("every spotlight item opens its page, a title in progress plays through open and a recommended one through trailer")
def _() -> None:
    actions_contract(read(PROVIDER))


@check("a recommended slot that plays through the open link is refused")
def _() -> None:
    rejects(actions_contract, changed(read(PROVIDER), SLOT_TRAILER, SLOT_RESUME))


@check("a slot in progress that plays through the trailer link is refused")
def _() -> None:
    provider = read(PROVIDER)
    arm = "        case .continueWatching:\n"
    rejects(actions_contract, changed(provider, arm + SLOT_RESUME, arm + SLOT_TRAILER))


@check("a spotlight item whose display action is the trailer link, or is missing, is refused")
def _() -> None:
    provider = read(PROVIDER)
    trailer = SLOT_DISPLAY.replace("= open", "= TopShelfSnapshot.trailerURL(type: item.type, id: item.id)"
                                   ".map(TVTopShelfAction.init)")
    rejects(actions_contract, changed(provider, SLOT_DISPLAY, trailer))
    rejects(actions_contract, changed(provider, SLOT_DISPLAY, ""))


@check("a switch over the slot kind with a catch-all, or one arm for both kinds, is refused")
def _() -> None:
    provider = read(PROVIDER)
    rejects(actions_contract, changed(provider, "        case .recommended:\n", "        default:\n"))
    both = "        case .continueWatching, .recommended:\n"
    merged = changed(provider, "        case .recommended:\n" + SLOT_TRAILER, "")
    rejects(actions_contract, changed(merged, "        case .continueWatching:\n", both))


@check("a poster in rows that plays through the trailer link is refused")
def _() -> None:
    trailer = SLOT_TRAILER.replace("            shelf", "        shelf")
    rejects(actions_contract, changed(read(PROVIDER), POSTER_PLAY, trailer))


@check("the provider and the snapshot contract import nothing beyond Foundation, TVServices and os")
def _() -> None:
    extension_imports_contract(read(PROVIDER))
    extension_imports_contract(read(SNAPSHOT))


@check("an extension file that imports a user interface or image framework is refused")
def _() -> None:
    provider = read(PROVIDER)
    for added in ("import UIKit\n", "import ImageIO\n", "@preconcurrency import AVFoundation\n"):
        rejects(extension_imports_contract, changed(provider, PROVIDER_IMPORT, PROVIDER_IMPORT + added))
    snapshot = read(SNAPSHOT)
    rejects(extension_imports_contract, changed(snapshot, "import Foundation\n", "import Foundation\nimport CryptoKit\n"))


@check("the provider's one log line carries layout= and rec= and only closed words and counts")
def _() -> None:
    provider_log_contract(read(PROVIDER))


@check("a provider log line that writes a title, an id or a wide address is refused")
def _() -> None:
    provider = read(PROVIDER)
    for leak in ("result.items.first?.title ?? \"\"", "result.items.first?.id ?? \"\"",
                 "result.recommended.first?.wide ?? \"\"", "rendered.content.debugDescription"):
        written = LOG_RECOMMENDED + " privacy: .public) first=\\(" + leak + ","
        rejects(provider_log_contract, changed(provider, LOG_RECOMMENDED, written))


@check("a provider log line without the layout or the recommended count, or a second log line, is refused")
def _() -> None:
    provider = read(PROVIDER)
    rejects(provider_log_contract, changed(provider, LOG_LAYOUT, "shown=\\(rendered.shown.rawValue,"))
    rejects(provider_log_contract, changed(provider, LOG_RECOMMENDED, "more=\\(rendered.recommended,"))
    asked = LOG_LAYOUT.replace("rendered.shown.rawValue", "result.layout.rawValue")
    rejects(provider_log_contract, changed(provider, LOG_LAYOUT, asked))
    second = "        Self.log.debug(\"first=\\(result.items.first?.title ?? \"\", privacy: .public)\")\n"
    rejects(provider_log_contract, changed(provider, LOAD_END, second + LOAD_END))
    printed = "        print(result.items)\n"
    rejects(provider_log_contract, changed(provider, LOAD_END, printed + LOAD_END))


PREVIEWS = ROOT / "app/SourcesTV/TopShelfPreviews.swift"
PREVIEW_FETCHER = ROOT / "app/SourcesTV/TopShelfPreviewFetcher.swift"


def preview_handoff_contract(home: str, writer: str, store: str, fetcher: str) -> None:
    """Only the admitted Home poster can trigger a transfer. The current shelf and permissions guard every handoff."""
    def requires(source: str, anchor: str, *checks: str) -> None:
        body = squeeze(block(scan(source, keep_literals=True), anchor))
        for part in checks:
            if part not in body:
                raise ValueError(f"{anchor} no longer checks {part}")
            body = body.split(part, 1)[1]

    requires(home, "func fetchTrailer(for hero:", "title.preview(sources: sources", "guard let found, current() else",
             "found.request.flatMap { TopShelfPreviews.offer($0, for: title, sources: sources, stillFocused: current) }")
    requires(home, "private func restartPreview()", "TopShelfPreviews.cancel(ticket)", "resolvedSources = nil")
    requires(writer, "static func previewItem(", "publishedSpotlight, isPrivateGroup, requestedLayout == .spotlight",
             "remoteSpotlightOn", "parts.continueWatchingIsLocal, ownsComposition(parts)", "$0.id == title.id",
             "$0.type == title.type", "storedWide(")
    requires(writer, "private static func publish(_ content:", "TopShelfPreviews.attaching(to: content)",
             "TopShelfSnapshot.writeOutcome(content)")
    requires(store, "private static var enabled:", "TopShelfPlan.permitsPreview(", '"stremiox.autoplayTrailers"',
             "savesData: networkUse.pausesAutomaticTrailers", "isVideoAutoplayEnabled", "!UIAccessibility.isReduceMotionEnabled")
    requires(store, "private static var mayTransfer:", "guard !networkUse.pausesAutomaticTrailers",
             "case .offline, .unknown: return false")
    requires(store, "var valid:", "access.isCurrent", "PosterTrailerSession.permitted(.shared)",
             "!LiveStationPrivacy.membership.withholds(title.id)", "PosterTrailerSession.sources(title) == sources")
    requires(store, "static func offer(", "trailer.directURL, trailer.playableURL == direct",
             "TopShelfSnapshotWriter.previewItem(for: title)", "Task.sleep(", "pending?.ticket == ticket",
             "stillFocused() && mayTransfer && grant.valid", "current(), await AddonURLGuard.validate(direct,",
             "access: .publicNetwork) == nil, current()", "TopShelfPreviewFetcher.fetch(direct, to: temporary), current()",
             "commit(temporary", "ready.append", "TopShelfSnapshotWriter.publishCurrent()")
    requires(fetcher, "static func playable(", "file.isFileURL", "AVAssetReferenceRestrictions.forbidAll",
             ".isPlayable, .hasProtectedContent", ".video", ".audio")
    requires(fetcher, "static func fetch(", "URLSessionConfiguration.ephemeral", "config.httpCookieStorage = nil",
             "config.urlCredentialStorage = nil", "config.networkServiceType = .background",
             "withTaskCancellationHandler", "await playable(temporary)", "onCancel:")
    if re.search(r"allows(?:Expensive|Constrained)NetworkAccess\s*=\s*false", scan(fetcher, keep_literals=False)):
        raise ValueError("network cost bypasses the active Save Data choice")
    requires(fetcher, "willPerformHTTPRedirection response:", "completionHandler(nil)")


@check("only the verified, still-focused, public direct movie can reach a private spotlight")
def _() -> None:
    preview_handoff_contract(read(HOME), read(WRITER), read(PREVIEWS), read(PREVIEW_FETCHER))


@check("dropping current ownership, Save Data, provider admission or AV validation is refused")
def _() -> None:
    home, writer, store, fetcher = read(HOME), read(WRITER), read(PREVIEWS), read(PREVIEW_FETCHER)
    for gate in ("savesData: networkUse.pausesAutomaticTrailers", "guard !networkUse.pausesAutomaticTrailers",
                 "PosterTrailerSession.sources(title) == sources",
                 "stillFocused() && mayTransfer && grant.valid", "trailer.playableURL == direct",
                 "AddonURLGuard.validate(direct, access: .publicNetwork) == nil",
                 "TopShelfPreviewFetcher.fetch(direct, to: temporary), current()"):
        rejects(preview_handoff_contract, home, writer, changed(store, gate, "true"), fetcher)
    rejects(preview_handoff_contract, home, changed(writer, "publishedSpotlight, isPrivateGroup,", ""), store, fetcher)
    for cost in ("Expensive", "Constrained"):
        rejects(preview_handoff_contract, home, writer, store, changed(fetcher, "config.urlCache = nil",
                f"config.urlCache = nil\n        config.allows{cost}NetworkAccess = false"))
    rejects(preview_handoff_contract, home, writer, store, changed(fetcher, "await playable(temporary)", "true"))
    rejects(preview_handoff_contract, home, writer, store, changed(fetcher, "completionHandler(nil)", "completionHandler(request)"))


# The wide-art fetcher: one session, one temporary file, nothing else

FETCHER = ROOT / "app/SourcesTV/TopShelfWideArtFetcher.swift"
FETCHER_SOURCE = "app/SourcesTV/TopShelfWideArtFetcher.swift"
FETCHER_TEST = "app/Tests/TopShelfWideArtFetcherTests.swift"
FETCHER_SLICE = ("app/SourcesShared/TopShelfSnapshot.swift", PLAN_SOURCE, "app/SourcesShared/TraktArtworkPolicy.swift",
                 FETCHER_SOURCE)
FETCHER_IMPORTS = ("Foundation", "ImageIO", "CoreGraphics", "CoreText")
FETCHER_NEVER = ("MainActor", "OperationQueue", "Thread", "NotificationCenter", "detached", "concurrent",
                 "UserDefaults", "Bundle", "ProcessInfo", "containerURL", "appGroupID", "appGroupSource", "FileManager",
                 "removeItem", "moveItem", "copyItem", "replaceItemAt", "rename", "unlink", "createDirectory",
                 "commitWideArtwork", "pruneWideArtwork", "clearWideArtworkCache", "storeArtwork", "writeResult",
                 "writeOutcome", "TopShelfSnapshotWriter")
TASK_STARTED = re.compile(r"(?<![A-Za-z0-9_.])Task\s*[({]")
SHARED_SESSION = re.compile(r"URLSession\s*\.\s*shared(?![A-Za-z0-9_])")
SESSION_MADE = re.compile(r"(?<![A-Za-z0-9_.])URLSession\s*\(")
FETCHER_SESSION = "URLSession(configuration: configuration, delegate: RedirectDelegate(), delegateQueue: nil)"
EPHEMERAL = "URLSessionConfiguration.ephemeral"
REQUEST_CALL = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)\s*\.\s*(?:bytes|data|download|upload)\s*\(\s*(?:for|from|with)\s*:")
WRITE_CALL = re.compile(r"\.\s*write\s*\(\s*to\s*:\s*([A-Za-z_][A-Za-z0-9_]*)\s*[,)]")
REDIRECT_CLASS = "final class RedirectDelegate"
REDIRECT_HOP = "willPerformHTTPRedirection"
REDIRECT_END = "didCompleteWithError"
FETCHER_IMPORT = "import ImageIO\n"
FETCH = ("    static func fetch(_ address: String, to temporary: URL, maxPixelWidth: Int,\n"
         "                      measured: (@Sendable (Int) -> Void)? = nil) async -> TopShelfPlan.WideFetchEnd {\n")
FETCH_WRITE = "            try jpeg.write(to: temporary, options: .atomic)\n"
FETCH_REQUEST = "            let (bytes, response) = try await session.bytes(for: request)\n"
HOP_SECURE = "guard let url = request.url, TopShelfWideArtFetcher.isSecure(url),\n"
HOP_BUDGET = "redirects.admit(taskID: task.taskIdentifier) else {\n"
HOP_FINISH = "            redirects.finish(taskID: task.taskIdentifier)\n"
DECODE_QUEUE = 'private static let decodeQueue = DispatchQueue(label: "", qos: .utility)'
OFF_POOL = "static func examineOffPool("
OFF_POOL_SHAPE = ("let ticket = DecodeTicket() return await withTaskCancellationHandler { "
                  "await withCheckedContinuation { (continuation: CheckedContinuation<Examined, Never>) -> Void in "
                  "let delivery: @Sendable (Examined) -> Void = { (result: Examined) -> Void in "
                  "continuation.resume(returning: result) } guard ticket.start(delivery) else { return } "
                  "let work: @Sendable () -> Void = { () -> Void in ticket.finish(examine(statusCode: statusCode, "
                  "mimeType: mimeType, body: body, maxPixelWidth: maxPixelWidth, logo: logo, ticket: ticket, title: title)) } "
                  "decodeQueue.async(execute: work) } } onCancel: { ticket.cancel() }")
ENCODE = "static func encodeJPEG("
FETCH_EXAMINE = "let examined = await examineOffPool(statusCode: status, mimeType: mime, body: body,"


def fetcher_contract(fetcher: str) -> None:
    """The fetcher downloads through its one session and writes the one temporary file it is given.

    It runs wherever its caller runs, never on the main actor by its own choice, starts no task and keeps no
    variable, so a pass can cancel it and two passes cannot share state through it. Its one queue is the serial
    decode queue `decode_queue_contract` describes. It reads no preference and
    no group, and renames, commits or removes nothing: the wide folder and every decision about what is shown
    belong to the writer. It imports no user interface framework, only what reads and encodes an image.
    """
    code = scan(fetcher, keep_literals=False)
    imports = IMPORTS.findall(code)
    if "Foundation" not in imports or "ImageIO" not in imports:
        raise ValueError("the fetcher does not import Foundation and ImageIO")
    for name in imports:
        if name not in FETCHER_IMPORTS:
            raise ValueError(f"the fetcher imports {name}")
    for name in FETCHER_NEVER:
        if mentions(code, name):
            raise ValueError(f"the fetcher uses {name}")
    if TASK_STARTED.search(code) or STATIC_VARIABLE.search(code):
        raise ValueError("the fetcher starts a task or keeps a static variable")
    if SHARED_SESSION.search(code) or code.count(EPHEMERAL) != 1:
        raise ValueError("the fetcher does not build its own ephemeral session")
    made = [code[m.start():closing(code, code.index("(", m.start()), "()") + 1] for m in SESSION_MADE.finditer(code)]
    if made != [FETCHER_SESSION]:
        raise ValueError("the fetcher's one session is not built with its redirect delegate")
    requests = [(enclosing(code, m.start()), m.group(1)) for m in REQUEST_CALL.finditer(code)]
    if sorted(requests) != [("fetch", "session"), ("fetchLogo", "session")]:
        raise ValueError("only a backdrop and its optional logo may use the ephemeral session")
    logo = squeeze(block(code, "private static func fetchLogo("))
    if "TopShelfSnapshot.spotlightLogoAddress(forBackdrop: address)" not in logo or \
            "readBody(bytes, expectedLength: reply.expectedContentLength, limit: maxLogoBytes)" not in logo or \
            "try await session.bytes(for: request)" not in logo or "timeoutInterval: 1.5" not in logo:
        raise ValueError("a logo must come from the approved backdrop and use the short, bounded read")
    if [m.group(1) for m in WRITE_CALL.finditer(code)] != ["temporary"]:
        raise ValueError("the fetcher writes something other than the one temporary file it is given")


def decode_queue_contract(fetcher: str) -> None:
    """Every decode and encode runs on one serial queue of the fetcher's own, never on the task's thread.

    The cooperative pool has a thread per core, and an image decode holds its thread for as long as it runs and
    looks at no cancellation, so a fetch hands the whole response to `examineOffPool`. That queues the decision on
    `decodeQueue`, which is serial, so the pass and the playback prefetch never decode two images at once, and it
    waits through a ticket that is resumed once: by the decision, or at once by the task's cancellation. A cancelled
    ticket skips a decode not yet started and stops between the thumbnail and the JPEG of one that has.
    """
    code = scan(fetcher, keep_literals=False)
    if code.count("DispatchQueue(") != 1 or DECODE_QUEUE not in squeeze(code):
        raise ValueError("the fetcher does not build exactly one serial decode queue of its own")
    if [squeeze(argument) for _, argument in calls(code, "decodeQueue.async")] != ["execute: work"] or \
            enclosing(code, calls(code, "decodeQueue.async")[0][0]) != "examineOffPool":
        raise ValueError("something other than examineOffPool runs on the decode queue")
    if squeeze(block(code, OFF_POOL)) != OFF_POOL_SHAPE:
        raise ValueError("the decode does not wait through a ticket a cancellation resumes at once")
    examined = [enclosing(code, index) for index, _ in calls(code, "examine")]
    if examined != ["examineOffPool"] or FETCH_EXAMINE not in squeeze(block(code, FETCH)):
        raise ValueError("a fetch decides its response on the task's own thread")
    encode = block(code, ENCODE)
    thumbnail, checked, destination = (encode.find("CGImageSourceCreateThumbnailAtIndex("),
                                       encode.find("ticket?.isCancelled != true"),
                                       encode.find("CGImageDestinationCreateWithData("))
    if not 0 <= thumbnail < checked < destination:
        raise ValueError("an encode does not look at its ticket between the thumbnail and the JPEG")
    if "ticket?.isCancelled != true" not in squeeze(block(code, "static func examine(")):
        raise ValueError("a decode does not look at its ticket before it starts")


INSPECTED = "private static func inspected("
READ_BODY = "static func readBody<"
READ_LOOP = ("let cap = max(0, min(limit, maxSourceBytes)) var buffer: [UInt8] = [] if expectedLength > 0 { buffer.reserveCapacity(Int(clamping: "
             "min(expectedLength, Int64(cap)))) } for try await byte in bytes { "
             "guard buffer.count < cap else { return .tooLarge } "
             "if buffer.count % cancellationStride == 0, Task.isCancelled { return .cancelled } "
             "buffer.append(byte) } return .complete(Data(buffer))")
FETCH_READ = "switch try await readBody(bytes, expectedLength: reply.expectedContentLength) {"


def body_read_contract(fetcher: str) -> None:
    """A body is read into one byte array under the cap and turned into `Data` once, never appended byte by byte.

    Appending one byte at a time to `Data` costs several times the array append for the same bytes, on every
    image the shelf asks for. The fetch reads its one response through `readBody` alone.
    """
    code = scan(fetcher, keep_literals=False)
    if squeeze(block(code, READ_BODY)) != READ_LOOP:
        raise ValueError("a body is not read into one byte array under the cap, looking at cancellation")
    fetch = squeeze(block(code, FETCH))
    if FETCH_READ not in fetch or "for try await" in fetch:
        raise ValueError("the fetch reads its body somewhere other than readBody")


def signature_first_contract(fetcher: str) -> None:
    """ImageIO reads a body only when its first bytes are those of a type the fetcher decodes.

    A GIF of thousands of frames, or any container ImageIO knows, would otherwise be parsed to count its frames
    before its type was refused. The signature is checked before an image source is made, and the type the source
    reports before its frame count.
    """
    code = block(scan(fetcher, keep_literals=False), INSPECTED)
    sniffed, made = code.find("hasDecodableSignature(data)"), code.find("CGImageSourceCreateWithData(")
    typed, counted = code.find("CGImageSourceGetType("), code.find("CGImageSourceGetCount(")
    if not 0 <= sniffed < made or not 0 <= made < typed < counted:
        raise ValueError("ImageIO reads a body before its signature, or counts frames before checking the type")


def redirect_contract(fetcher: str) -> None:
    """A redirect is followed only to an https address with a host, and only while the shared budget admits it.

    The delegate counts hops in `TraktArtworkPolicy.RedirectBudget`, refuses by handing back nil, and forgets a
    task's count when the task ends.
    """
    code = scan(fetcher, keep_literals=False)
    delegate = block(code, REDIRECT_CLASS)
    if not re.search(r"TraktArtworkPolicy\s*\.\s*RedirectBudget\s*\(\s*\)", delegate):
        raise ValueError("the redirect delegate does not count hops in the shared budget")
    hop = block(delegate, REDIRECT_HOP)
    for name in ("isSecure", "admit"):
        if not mentions(hop, name):
            raise ValueError(f"a redirect is followed without {name}")
    if not re.search(r"completionHandler\s*\(\s*nil\s*\)", hop):
        raise ValueError("a refused redirect is not handed back as nil")
    if not mentions(block(delegate, REDIRECT_END), "finish"):
        raise ValueError("a finished task's hops are never forgotten")


def fetcher_parity_contract(script: str) -> None:
    """The fetcher's slice test is compiled beside the real sources with the strict flags, and then run."""
    build, following, product = slice_build(script, FETCHER_TEST)
    words = build.replace("\\\n", " ").split()
    if words[0] != "swiftc":
        raise ValueError("the fetcher test is not compiled by swiftc")
    for needed in STRICT_FLAGS + FETCHER_SLICE:
        if needed not in words:
            raise ValueError(f"the fetcher test is compiled without {needed}")
    if following != product:
        raise ValueError("the fetcher test is compiled but not run straight after")


@check("the fetcher asks through its one ephemeral session and writes only the temporary file it is given")
def _() -> None:
    fetcher_contract(read(FETCHER))


@check("every decode and encode runs on the fetcher's one serial queue, and a cancellation ends the wait at once")
def _() -> None:
    decode_queue_contract(read(FETCHER))


@check("a concurrent decode queue, a decode on the task's thread or a wait a cancellation cannot end is refused")
def _() -> None:
    fetcher = read(FETCHER)
    rejects(fetcher_contract, changed(fetcher, 'qos: .utility)', 'qos: .utility, attributes: .concurrent)'))
    rejects(decode_queue_contract, changed(fetcher, "        let examined = await examineOffPool(statusCode:",
                                           "        let examined = examine(statusCode:"))
    rejects(decode_queue_contract, changed(fetcher, "            decodeQueue.async(execute: work)\n",
                                           "            work()\n"))
    rejects(decode_queue_contract, changed(fetcher, "        } onCancel: {\n            ticket.cancel()\n",
                                           "        } onCancel: {\n"))
    rejects(decode_queue_contract, changed(fetcher, "        guard ticket?.isCancelled != true,\n              let destination",
                                           "        guard let destination"))


@check("a body is read into one byte array under the cap, through readBody alone")
def _() -> None:
    body_read_contract(read(FETCHER))


@check("ImageIO reads a body only after its signature, and checks the type before counting frames")
def _() -> None:
    signature_first_contract(read(FETCHER))


@check("an image source made before the signature, or a frame count before the type, is refused")
def _() -> None:
    fetcher = read(FETCHER)
    rejects(signature_first_contract, changed(fetcher, "data.count <= maxSourceBytes, hasDecodableSignature(data),",
                                              "data.count <= maxSourceBytes,"))
    rejects(signature_first_contract, changed(fetcher, "              CGImageSourceGetCount(source) == 1,\n", "")
            .replace("let source = CGImageSourceCreateWithData(data as CFData, options),\n",
                     "let source = CGImageSourceCreateWithData(data as CFData, options),\n"
                     "              CGImageSourceGetCount(source) == 1,\n", 1))


@check("a fetcher that imports a user interface or shelf framework is refused")
def _() -> None:
    fetcher = read(FETCHER)
    for added in ("import UIKit\n", "import TVServices\n", "@preconcurrency import SwiftUI\n"):
        rejects(fetcher_contract, changed(fetcher, FETCHER_IMPORT, FETCHER_IMPORT + added))


@check("a fetcher that runs on the main actor, starts a task or keeps a variable is refused")
def _() -> None:
    fetcher = read(FETCHER)
    rejects(fetcher_contract, changed(fetcher, FETCH, "    @MainActor\n" + FETCH))
    for added in ("        Task { }\n", "        _ = Task.detached { }\n"):
        rejects(fetcher_contract, changed(fetcher, FETCH, FETCH + added))
    rejects(fetcher_contract, changed(fetcher, FETCH, "    static var attempts = 0\n" + FETCH))


@check("a fetcher that renames, commits or removes a file, or reads a group or a preference, is refused")
def _() -> None:
    fetcher = read(FETCHER)
    for added in ("            _ = TopShelfSnapshot.commitWideArtwork(temporary: temporary, for: address,"
                  " inContainer: temporary)\n",
                  "            try? FileManager.default.removeItem(at: temporary)\n",
                  "            _ = rename(temporary.path, temporary.path)\n",
                  "            _ = TopShelfSnapshot.containerURL\n",
                  "            _ = UserDefaults.standard.bool(forKey: \"shelf\")\n"):
        rejects(fetcher_contract, changed(fetcher, FETCH_WRITE, FETCH_WRITE + added))


@check("a fetcher that asks outside its session, or through a session with no redirect delegate, is refused")
def _() -> None:
    fetcher = read(FETCHER)
    rejects(fetcher_contract, changed(fetcher, FETCH_REQUEST, FETCH_REQUEST.replace("session.", "URLSession.shared.")))
    second = "            _ = try await session.data(for: request)\n"
    rejects(fetcher_contract, changed(fetcher, FETCH_REQUEST, FETCH_REQUEST + second))
    rejects(fetcher_contract, changed(fetcher, "limit: maxLogoBytes", "limit: maxSourceBytes"))
    rejects(fetcher_contract, changed(fetcher, "TopShelfSnapshot.spotlightLogoAddress(forBackdrop: address)", "address"))
    rejects(fetcher_contract, changed(fetcher, FETCHER_SESSION, FETCHER_SESSION.replace("RedirectDelegate()", "nil")))
    rejects(fetcher_contract, changed(fetcher, EPHEMERAL, "URLSessionConfiguration.default"))


@check("a fetcher that writes anywhere but its temporary file is refused")
def _() -> None:
    fetcher = read(FETCHER)
    rejects(fetcher_contract, changed(fetcher, FETCH_WRITE, FETCH_WRITE.replace("to: temporary", "to: url")))
    rejects(fetcher_contract, changed(fetcher, FETCH_WRITE, FETCH_WRITE + "            try body.write(to: temporary)\n"))


@check("a redirect is followed only to https and only while the shared budget admits it")
def _() -> None:
    redirect_contract(read(FETCHER))


@check("a redirect delegate without the https check, the budget or its cleanup is refused")
def _() -> None:
    fetcher = read(FETCHER)
    rejects(redirect_contract, changed(fetcher, HOP_SECURE, HOP_SECURE.replace("TopShelfWideArtFetcher.isSecure(url)",
                                                                               "url.host != nil")))
    rejects(redirect_contract, changed(fetcher, HOP_BUDGET, HOP_BUDGET.replace(
        "redirects.admit(taskID: task.taskIdentifier)", "true")))
    rejects(redirect_contract, changed(fetcher, HOP_FINISH, ""))


@check("the fetcher test is compiled with the strict flags beside the real sources and run")
def _() -> None:
    fetcher_parity_contract(read(PARITY))


@check("a fetcher test that is compiled without a strict flag or a real source, or never run, is refused")
def _() -> None:
    script = read(PARITY)
    build, _, product = slice_build(script, FETCHER_TEST)
    for dropped in STRICT_FLAGS + FETCHER_SLICE:
        rejects(fetcher_parity_contract, changed(script, build, changed(build, dropped + " ", "")))
    run = build + "\n" + product + "\n"
    rejects(fetcher_parity_contract, changed(script, run, build + "\n"))
    rejects(fetcher_parity_contract, changed(script, run, build + "\n: " + product + "\n"))


# The writer: the gate first, one composition, and the wide-art pass

WRITER = ROOT / "app/SourcesTV/TopShelfSnapshotWriter.swift"
APP_SHELL = ROOT / "app/SourcesTV/VortXTVApp.swift"
ROOT_TAB = ROOT / "app/SourcesTV/RootTabView.swift"
STRINGS = ROOT / "app/Resources/Localizable.xcstrings"
PUBLISH_CURRENT = "static func publishCurrent()"
GATE_GUARD = "guard !gate.isClosed else {"
INTENT_GUARD = "guard snapshot.intent.isCurrent() else {"
PUBLISH_EMPTY = "private static func publishEmpty("
CANCEL_WARM = "private static func cancelWarm("
CANCEL_WIDE = "private static func cancelWide("
COMPOSE_ROWS = "private static func composeAndPublish(continueWatching:"
COMPOSE_PARTS = "private static func composeAndPublish(_ parts:"
RECOMMENDED_CANDIDATES = "private static func recommendedCandidates("
COMMON_ITEMS = "private static func commonItems("
COMMON_WIDE_SLOT = "private static func commonWide("
BUILT_IN_CATALOGS = "private static func builtInCatalogs("
RECOMMENDED_SWITCH = "switch gate.recommendations {"
RECOMMENDED_ARMS = ("case .none: titles = [] case .common: titles = commonItems(picked.items) "
                    "case .all: titles = personalItems(picked.items, source: picked.source)")
SHELF_MARKERS = ("struct PublicationKey:", "static func publicationKey(", "static func items(\n",
                 "private static func shelfCandidates(", "private static func snapshotItems(",
                 "private static func shelfProgress(", "private static func shelfPoster(")
LOCAL_ONLY_LINES = ("let localOnly = TopShelfSnapshot.appGroupSource == .signer",
                    "HomeContinueWatchingSelection.current(core: core, profiles: profiles, localOnly: localOnly)")
COMMIT_GUARD = "HomeContinueWatchingSelection.permitsPrivateArtworkCommit("
SHELF_STRINGS = {"Continue Watching", "Recommended", "Up Next", "Recommended for You",
                 "Continue Watching \u00b7 %lld min left"}
CATALOG_NAMES = ("addonName", "transportUrl", "catalogKey", "manifest", "allCatalogs", "CatalogInfo", "engineIndex")
WINDOW_SHELL = "private struct WindowShell: View"
SCENE_ACTIVE = "if phase == .active"
SCENE_BACKGROUND = "if phase == .background"
SCENE_ACTIVE_CALL = "TopShelfSnapshotWriter.sceneDidBecomeActive()"
PLAYER_OBSERVER = ".onChange(of: presenter.request?.id)"
PLAYER_META = "if let meta = presenter.request?.meta"
PREFETCH_CALL = "TopShelfSnapshotWriter.prefetchWideArtwork(type: meta.type, id: meta.libraryId)"
START_WIDE = "private static func startWidePass("
LEASE_CLASS = "final class WideBackgroundLease"
LEASE_GUARD = "guard lease.id != .invalid else {"
WIDE_TASK = "Task.detached(priority: .utility)"
OWNS_WIDE = "private static func ownsWide("
CLAIM_WIDE = "private static func claimWideFetch("
COMMIT_WIDE = "private static func commitWideFetch("
NOTE_FAILED = "private static func noteFailedWide("
FINISH_WIDE = "private static func finishWidePass("
PREFETCH = "static func prefetchWideArtwork("
SCENE_DID_BECOME_ACTIVE = "static func sceneDidBecomeActive()"
OWNS_COMPOSITION = "private static func ownsComposition("
FENCED_CALLS = ("claimWideFetch", "commitWideFetch", "noteFailedWide", "finishWidePass")
GENERATION_FIRST = "guard generation == wideGeneration else { return }"
KIND_FIRST = "guard isCurrentWide(generation: generation, prefetch: prefetch) else { return }"
CURRENT_WIDE = "private static func isCurrentWide("
CURRENT_WIDE_BODY = "prefetch ? generation == widePrefetchGeneration : generation == wideGeneration"
OWNERSHIP_FIRST = "guard ownsWide(generation: generation, profileID: profileID, slots: slots),"
PASS_CONDITIONS = ("requested == .spotlight", "remoteOn", "parts.continueWatchingIsLocal", "!currentGate().isClosed")
PREFETCH_CONDITIONS = ("group == .canonical || group == .dedicated", "currentGate().continueWatching",
                       "requestedLayout == .spotlight", "remoteSpotlightOn", ".selection.source == .local")


def squeeze(text: str) -> str:
    """`text` with every run of white space made one space, for comparing short statements."""
    return re.sub(r"\s+", " ", text).strip()


def calls(code: str, name: str) -> List[Tuple[int, str]]:
    """Each call of `name` in comment-free code, as its position and its argument text. A declaration is no call."""
    found: List[Tuple[int, str]] = []
    for match in re.finditer(rf"(?<![A-Za-z0-9_]){re.escape(name)}\s*\(", code):
        if re.search(r"func\s+$", code[:match.start()]):
            continue
        opening = match.end() - 1
        found.append((match.start(), code[opening + 1:closing(code, opening, "()")]))
    return found


def functions(code: str) -> List[Tuple[str, int, int]]:
    """Each function in comment-free code, as its name and the span of its body."""
    spans: List[Tuple[str, int, int]] = []
    for match in re.finditer(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)", code):
        opening = code.find("{", match.end())
        spans.append((match.group(1), opening, closing(code, opening)))
    return spans


def enclosing(code: str, index: int) -> str:
    """The name of the innermost function whose body holds `index`."""
    inner = [(opening, name) for name, opening, end in functions(code) if opening < index < end]
    if not inner:
        raise ValueError("a call stands outside every function")
    return max(inner)[1]


def main_actor_function(code: str, name: str) -> bool:
    """Whether the one function called `name` is declared on the main actor."""
    declarations = list(re.finditer(rf"\bfunc\s+{re.escape(name)}\s*\(", code))
    if len(declarations) != 1:
        raise ValueError(f"expected exactly one function {name}")
    head = code[:declarations[0].start()]
    return re.search(r"@MainActor\s*(?:private\s+)?(?:static\s+)?$", head) is not None


def main_actor_runs(code: str) -> List[Tuple[int, int]]:
    """The span of every closure handed to `MainActor.run`."""
    spans: List[Tuple[int, int]] = []
    for match in re.finditer(r"MainActor\s*\.\s*run\b", code):
        opening = code.index("{", match.end())
        spans.append((opening, closing(code, opening)))
    return spans


def inside(spans: List[Tuple[int, int]], index: int) -> bool:
    return any(opening < index < end for opening, end in spans)


def guard_condition(code: str, start: int) -> Tuple[str, int]:
    """The condition of the first `guard` at or after `start`, and where its else block ends."""
    guard = code.index("guard", start)
    otherwise = code.index("else {", guard)
    return code[guard + len("guard"):otherwise], closing(code, otherwise + len("else "))


def gate_first_contract(writer: str) -> None:
    """`publishCurrent` asks the gate before it selects anything, and a closed gate publishes the empty shelf.

    Nothing is selected, looked up or started before the gate. The ownership check of the selection comes next,
    with no way out in between, so it is reached whether or not Continue Watching is shown: the owner profile has
    the same id on every account, and a recommended part is never written for a selection that is not current. A
    selection that is not current only publishes the empty shelf for that reason, and the reason alone decides
    what happens to the wide folder.
    """
    body = block(scan(writer, keep_literals=False), PUBLISH_CURRENT)
    gate, selection, intent = body.find("TopShelfPlan.gate("), body.find("publicationSnapshot("), body.find(INTENT_GUARD)
    if min(gate, selection, intent) < 0:
        raise ValueError("publishCurrent no longer asks the gate, the selection and its ownership")
    if not gate < selection < intent:
        raise ValueError("publishCurrent does not ask the gate first and the ownership check right after the selection")
    for name in ("publicationSnapshot", "HomeContinueWatchingSelection", "CoreBridge", "composeAndPublish",
                 "recommendedCandidates", "Task", "warmTraktArtwork"):
        if mentions(body[:gate], name):
            raise ValueError(f"publishCurrent reaches {name} before the gate")
    if squeeze(block(body, GATE_GUARD)) != "publishEmpty(.gateClosed) return":
        raise ValueError("a closed gate does more or less than publish the empty shelf for its reason")
    opening = body.index("{", body.index(GATE_GUARD))
    if mentions(body[closing(body, opening) + 1:intent], "return"):
        raise ValueError("publishCurrent can leave between the gate and the ownership check")
    if squeeze(block(body, INTENT_GUARD)) != "publishEmpty(.staleIntent) return":
        raise ValueError("a selection that is not current does more or less than publish the empty shelf")


def empty_publication_contract(writer: str, plan: str) -> None:
    """Every empty publication goes through `publishEmpty`, names its reason and clears what that reason clears.

    `publishEmpty` is the only place an empty list of titles is written. It clears the private poster folder,
    stops both passes and leaves the wide folder to `TopShelfPlan.wipesWideFolder`, so the one rule for that
    folder is the plan's; `cancelWarm` never touches it. `publish` takes a whole content, writes it once and is
    called by the composition and by `publishEmpty` alone, so no part is written by itself and no bare list of
    rows reaches the file.
    """
    code = scan(writer, keep_literals=False)
    declared = re.search(r"enum EmptyReason: String, Sendable \{ case ([^}]*) \}", scan(plan, keep_literals=False))
    if not declared:
        raise ValueError("the plan names no empty reasons")
    reasons = {name.strip() for name in declared.group(1).split(",")}
    empties = calls(code, "publishEmpty")
    if not empties:
        raise ValueError("nothing publishes the empty shelf through publishEmpty")
    for _, argument in empties:
        named = re.fullmatch(r"\s*\.([A-Za-z]+)\s*", argument)
        if not named or named.group(1) not in reasons:
            raise ValueError(f"an empty publication names no reason of the plan: {argument.strip()!r}")
    empty = block(code, PUBLISH_EMPTY)
    for needed in ("cancelWarm(clearArtwork: true)",
                   "cancelWide(clear: TopShelfPlan.wipesWideFolder(onEmpty: reason, group: TopShelfSnapshot.appGroupSource))"):
        if needed not in empty:
            raise ValueError(f"publishEmpty does not call {needed}")
    if code.count("items: []") != empty.count("items: []") or empty.count("items: []") != 1:
        raise ValueError("an empty list of titles is written outside publishEmpty")
    declarations = re.findall(r"\bfunc\s+publish\s*\(([^)]*)\)", code)
    if len(declarations) != 1 or not declarations[0].strip().startswith("_ content: TopShelfSnapshot.Content"):
        raise ValueError("publish is not the one function that takes a whole content")
    writes = calls(code, "writeResult") + calls(code, "writeOutcome")
    if [squeeze(argument) for _, argument in writes] != ["content"]:
        raise ValueError("the writer writes something other than the one content publish is given")
    for index, _ in calls(code, "publish"):
        if enclosing(code, index) not in ("composeAndPublish", "publishEmpty"):
            raise ValueError(f"{enclosing(code, index)} publishes outside the composition and publishEmpty")
    warm = block(code, CANCEL_WARM)
    if "clearArtworkCache()" not in warm or "wide" in warm.lower():
        raise ValueError("cancelWarm does not own exactly the private poster folder")
    wide = block(code, CANCEL_WIDE)
    cleared = wide.find("guard clear else { return }")
    if cleared < 0 or "TopShelfSnapshot.clearWideArtworkCache()" not in wide[cleared:]:
        raise ValueError("cancelWide does not wipe the wide folder when it is asked to")


def composition_contract(writer: str) -> None:
    """The recommended part is what `TopShelfPlan.select` returned, and the common list reads no focus.

    `recommendedCandidates` is the one place that asks `resolve` and `select`, and it returns the output of
    `select` under the gate's scope or nothing at all. The scope picks how that output is written: the common
    list of a group other apps can read is written from the candidate alone, with no hero from the viewer's focus
    and no address but the id-derived one.
    """
    code = scan(writer, keep_literals=False)
    for name in ("TopShelfPlan.resolve", "TopShelfPlan.select", "recommendedCandidates"):
        found = calls(code, name)
        if len(found) != 1:
            raise ValueError(f"expected exactly one call of {name}")
        where = enclosing(code, found[0][0])
        if where != ("composeAndPublish" if name == "recommendedCandidates" else "recommendedCandidates"):
            raise ValueError(f"{name} is called from {where}")
    candidates = block(code, RECOMMENDED_CANDIDATES)
    for statement in re.findall(r"\breturn\b[^\n]*", candidates):
        returned = squeeze(statement).rstrip("} ")
        if returned != "return (nil, [])" and not returned.startswith("return TopShelfPlan.select("):
            raise ValueError(f"recommendedCandidates returns something select did not: {returned!r}")
    selected = calls(candidates, "TopShelfPlan.select")[0][1]
    if "scope: gate.recommendations" not in selected or "excluding: continueWatching" not in selected:
        raise ValueError("select is not asked under the gate's scope and the Continue Watching part")
    if squeeze(block(block(code, COMPOSE_ROWS), RECOMMENDED_SWITCH)) != RECOMMENDED_ARMS:
        raise ValueError("a scope writes its titles from something other than what select returned")
    for anchor in (COMMON_ITEMS, COMMON_WIDE_SLOT):
        common = block(code, anchor)
        for name in ("cachedHero", "FocusedItemModel", "hero", "background", "backdrop"):
            if mentions(common, name):
                raise ValueError(f"the common list reads {name}")
    if "supplied: nil" not in block(code, COMMON_WIDE_SLOT):
        raise ValueError("a common slot is asked from an address beside the id-derived one")


def strings_contract(writer: str, catalog: str) -> None:
    """The writer localizes exactly the shelf strings, and the string catalog holds each of them."""
    keys = set()
    for literal in re.findall(r'String\(localized:\s*"((?:[^"\\]|\\.)*)"\)', scan(writer, keep_literals=True)):
        keys.add(re.sub(r"\\\([^)]*\)", "%lld", literal))
    if keys != SHELF_STRINGS:
        raise ValueError(f"the writer localizes {sorted(keys)} instead of the shelf strings")
    strings = json.loads(catalog)["strings"]
    for key in sorted(SHELF_STRINGS):
        if key not in strings:
            raise ValueError(f"the string catalog has no entry for {key!r}")


def marker_blocks(writer: str) -> List[str]:
    """The seven declarations the Continue Watching selection script slices, found as that script finds them."""
    found: List[str] = []
    for marker in SHELF_MARKERS:
        if writer.count(marker) != 1:
            raise ValueError(f"expected exactly one {marker!r} for the sliced fixture")
        opening = writer.index("{", writer.index(marker))
        found.append(writer[opening:closing(writer, opening) + 1])
    return found


def shelf_markers_contract(writer: str) -> None:
    """The sliced declarations, the signer selection and the two private poster commit guards stay as they were.

    The selection test compiles the seven marked declarations alone, so they keep their names and gain nothing
    that needs the rest of the writer: the decoration, the hero cache and the composition stay outside them.
    """
    for body in marker_blocks(writer):
        for name in ("decorate", "cachedHero", "composeAndPublish", "localized"):
            if name in body:
                raise ValueError(f"a sliced declaration reaches {name}")
    for line in LOCAL_ONLY_LINES + ("lastPrivateContext == context",):
        if line not in writer:
            raise ValueError(f"the writer no longer holds {line!r}")
    if writer.count(COMMIT_GUARD) != 2:
        raise ValueError("the private poster store and its final publication no longer both call the commit guard")
    for dash in LONG_DASHES:
        if dash in writer:
            raise ValueError("the writer holds a long dash as a character")


def catalog_names_contract(writer: str) -> None:
    """The writer reads no catalog key and no add-on name, and a built-in row gives it items, never its title."""
    code = scan(writer, keep_literals=False)
    for name in CATALOG_NAMES:
        if mentions(code, name):
            raise ValueError(f"the writer reads {name}")
    if mentions(block(code, BUILT_IN_CATALOGS), "title"):
        raise ValueError("the built-in catalog list reads a row's title")


def shell_contract(app: str) -> None:
    """The window shell still publishes on leaving for the background, and lets the writer act on becoming active."""
    shell = block(scan(app, keep_literals=False), WINDOW_SHELL)
    if "TopShelfSnapshotWriter.publishCurrent()" not in block(shell, SCENE_BACKGROUND):
        raise ValueError("the background block no longer publishes the shelf")
    if SCENE_ACTIVE_CALL not in block(shell, SCENE_ACTIVE) or shell.count(SCENE_ACTIVE_CALL) != 1:
        raise ValueError("the active block does not call sceneDidBecomeActive exactly once")


def prefetch_call_contract(root: str) -> None:
    """The player observer asks for the playing title's wide image only when the request carries its meta."""
    observer = block(scan(root, keep_literals=False), PLAYER_OBSERVER)
    if PREFETCH_CALL not in block(observer, PLAYER_META) or observer.count("prefetchWideArtwork") != 1:
        raise ValueError("the player observer does not prefetch exactly once, from the request's meta")


def wide_lease_contract(writer: str) -> None:
    """The wide-art pass is one detached utility task inside a background task that is always ended.

    The background task is begun first and the pass starts only when it was granted. Its expiration cancels the
    pass and ends the task before the handler returns, on the main thread the system calls it on, as the system
    requires; the pass ends it on every other exit, as the last thing it does; the lease ends it once.
    """
    code = scan(writer, keep_literals=False)
    start = block(code, START_WIDE)
    if squeeze(block(start, "beginBackgroundTask(")) != "MainActor.assumeIsolated { () -> Void in lease.expire() }":
        raise ValueError("the background task's expiration does not expire the lease before the handler returns")
    lease, task = start.find(LEASE_GUARD), start.find(WIDE_TASK)
    if lease < 0 or task < 0 or not lease < task:
        raise ValueError("the pass is not a detached utility task started after the background task was granted")
    if squeeze(block(start, LEASE_GUARD)) != "lastWidePassEnded = Date() return":
        raise ValueError("a refused background task does something other than end the attempt")
    work = squeeze(block(start, WIDE_TASK))
    if not work.startswith("await warmWideArtwork(") or not work.endswith("await lease.finish()") or "return" in work:
        raise ValueError("the pass does not end its background task as the last thing it does")
    if len(calls(code, "warmWideArtwork")) != 1:
        raise ValueError("the pass is started somewhere other than under its background task")
    holder = block(code, LEASE_CLASS)
    expire, finish = squeeze(block(holder, "func expire()")), squeeze(block(holder, "func finish()"))
    if "worker?.cancel()" not in expire or not expire.endswith("finish()"):
        raise ValueError("the lease's expiration does not cancel the pass and end the task")
    if "if id != .invalid { app.endBackgroundTask(id); id = .invalid }" not in finish:
        raise ValueError("the lease does not end its background task exactly once")


def wide_fence_contract(writer: str) -> None:
    """Every store and commit of a wide image is decided on the main actor, and no image is fetched there.

    Each claim, commit, failure note and pass end runs inside a `MainActor.run` closure and first checks the
    fence: the claim and the commit through `ownsWide`, which compares the generation, the active profile and the
    gate; the note and the end through the generation. `commitWideArtwork` is called only by the commit, so the
    check and the rename happen in one main-actor turn. The fetcher is never called on the main actor. The folder
    is pruned at the end of a pass that still owns it, and otherwise only through `pruneSignerWideFolder`, on a
    group other apps can read and while no pass runs (see `signer_prune_contract`).
    """
    code = scan(writer, keep_literals=False)
    runs = main_actor_runs(code)
    for name in FENCED_CALLS:
        found = calls(code, name)
        if not found or not all(inside(runs, index) for index, _ in found):
            raise ValueError(f"{name} is called outside a MainActor.run closure")
    owns = block(code, OWNS_WIDE)
    for name in ("isCurrentWide", "activeID", "currentGate"):
        if not mentions(owns, name):
            raise ValueError(f"the wide fence does not compare {name}")
    if squeeze(block(code, CURRENT_WIDE)) != CURRENT_WIDE_BODY:
        raise ValueError("the pass and the prefetch are not each fenced by their own generation")
    for anchor in (CLAIM_WIDE, COMMIT_WIDE):
        if not squeeze(block(code, anchor)).startswith(OWNERSHIP_FIRST):
            raise ValueError(f"{anchor.split()[-1]} does not check the fence first")
    if not squeeze(block(code, NOTE_FAILED)).startswith(KIND_FIRST) or \
            not squeeze(block(code, FINISH_WIDE)).startswith(GENERATION_FIRST):
        raise ValueError("the note or the end of a pass does not check the generation first")
    committed = calls(code, "TopShelfSnapshot.commitWideArtwork")
    if len(committed) != 1 or enclosing(code, committed[0][0]) != "commitWideFetch":
        raise ValueError("a wide image is committed outside the fenced commit")
    for index, _ in calls(code, "TopShelfWideArtFetcher.fetch"):
        if inside(runs, index) or main_actor_function(code, enclosing(code, index)):
            raise ValueError("a wide image is fetched on the main actor")
    if not calls(code, "TopShelfWideArtFetcher.fetch"):
        raise ValueError("the writer no longer fetches through the wide-art fetcher")
    pruned = sorted(enclosing(code, index) for index, _ in calls(code, "TopShelfSnapshot.pruneWideArtwork"))
    finish = block(code, FINISH_WIDE)
    if pruned != ["finishWidePass", "pruneSignerWideFolder"] or \
            finish.find("ownsWide(") < 0 or not finish.find("ownsWide(") < finish.find("pruneWideArtwork("):
        raise ValueError("the wide folder is pruned somewhere other than the end of a pass that owns it")


def wide_files_contract(writer: str) -> None:
    """A task removes only its own temporary file, and the temporary file is the `.part` name of its address."""
    code = scan(writer, keep_literals=False)
    removals = calls(code, "removeItem")
    if not removals:
        raise ValueError("a fetch that is not committed leaves its temporary file behind")
    for index, argument in removals:
        if squeeze(argument) != "at: temporary" or main_actor_function(code, enclosing(code, index)):
            raise ValueError("a task removes something other than its own temporary file")
    for name, _, _ in functions(code):
        if name in ("wideStep", "claimWhenFree", "fetchAndCommit", "warmWideArtwork", "fetchWithinBudget") and \
                not main_actor_function(code, name):
            body = block(code, f"func {name}(")
            for reached in ("clearWideArtworkCache", "pruneWideArtwork", "cancelWide", "wideArtworkURL"):
                if mentions(body, reached):
                    raise ValueError(f"{name} reaches {reached} from a task")
    claim = squeeze(block(code, CLAIM_WIDE))
    if "let temporary = TopShelfSnapshot.temporaryWideArtworkURL(" not in claim or "return .fetch(temporary)" not in claim:
        raise ValueError("a fetch is handed a name other than the temporary one of its address")


def wide_start_contract(writer: str) -> None:
    """The pass and the prefetch start only for a local part, the spotlight, the remote switch on and an open gate.

    The prefetch starts only in a group no other app can read; on a signer group it is never started.
    """
    code = scan(writer, keep_literals=False)
    started = calls(code, "startWidePass")
    if len(started) != 1 or enclosing(code, started[0][0]) != "composeAndPublish":
        raise ValueError("the pass is started somewhere other than the composition")
    parts = block(code, COMPOSE_PARTS)
    start, position, conditions = parts.index("startWidePass("), parts.index("publish("), ""
    while 0 <= parts.find("guard", position, start):
        condition, position = guard_condition(parts, parts.find("guard", position, start))
        conditions += squeeze(condition) + " "
    for needed in PASS_CONDITIONS:
        if needed not in conditions:
            raise ValueError(f"the pass is started without {needed}")
    prefetch = block(code, PREFETCH)
    condition, end = guard_condition(prefetch, 0)
    for needed in PREFETCH_CONDITIONS:
        if needed not in squeeze(condition):
            raise ValueError(f"the prefetch is started without {needed}")
    if mentions(condition, "signer") or prefetch.find(WIDE_TASK) < end:
        raise ValueError("the prefetch can start on a signer group or before its conditions")


def scene_active_contract(writer: str) -> None:
    """Becoming active selects nothing and clears nothing: it writes the parts last composed again.

    It runs only when those parts still belong to the active profile under the same gate, and it tries undecided
    slots again without waiting for the cooldown.
    """
    code = scan(writer, keep_literals=False)
    active = block(code, SCENE_DID_BECOME_ACTIVE)
    for body in (active, block(code, COMPOSE_PARTS), block(code, OWNS_COMPOSITION)):
        for name in ("publicationSnapshot", "publishEmpty", "recommendedCandidates"):
            if mentions(body, name):
                raise ValueError(f"becoming active reaches {name}")
    if "ownsComposition(parts)" not in active or "ignoreCooldown: true" not in active:
        raise ValueError("becoming active writes parts it does not own, or waits for the cooldown")
    owns = block(code, OWNS_COMPOSITION)
    if "activeID == parts.profileID" not in owns or "currentGate() == parts.gate" not in owns:
        raise ValueError("the parts last composed are written again without the profile and the gate they were made for")


@check("publishCurrent asks the gate first, then the ownership check, and a closed gate publishes the empty shelf")
def _() -> None:
    gate_first_contract(read(WRITER))


@check("a publishCurrent that selects before the gate, or leaves before the ownership check, is refused")
def _() -> None:
    writer = read(WRITER)
    gate_then_selection = ("        let gate = TopShelfPlan.gate(input)\n"
                           "        guard !gate.isClosed else {\n            publishEmpty(.gateClosed)\n            return\n"
                           "        }\n        let snapshot = publicationSnapshot(core: .shared, profiles: profiles)\n")
    selection_then_gate = ("        let snapshot = publicationSnapshot(core: .shared, profiles: profiles)\n"
                           "        let gate = TopShelfPlan.gate(input)\n"
                           "        guard !gate.isClosed else {\n            publishEmpty(.gateClosed)\n            return\n"
                           "        }\n")
    rejects(gate_first_contract, changed(writer, gate_then_selection, selection_then_gate))
    rejects(gate_first_contract, changed(writer, "        let profiles = ProfileStore.shared\n        let input =",
                                         "        let profiles = ProfileStore.shared\n        _ = CoreBridge.shared.boardRows\n"
                                         "        let input ="))
    rejects(gate_first_contract, changed(writer, "        " + INTENT_GUARD + "\n",
                                         "        guard gate.continueWatching else { return }\n        " + INTENT_GUARD + "\n"))


@check("a closed gate or a stale selection that does more than publish the empty shelf for its reason is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(gate_first_contract, changed(writer, "            publishEmpty(.gateClosed)\n            return\n        }\n        let snapshot",
                                         "            composeAndPublish(continueWatching: [], source: nil, rows: [])\n"
                                         "            return\n        }\n        let snapshot"))
    rejects(gate_first_contract, changed(writer, "            publishEmpty(.staleIntent)\n",
                                         "            TopShelfSnapshot.clearWideArtworkCache()\n            publishEmpty(.staleIntent)\n"))
    rejects(gate_first_contract, changed(writer, "            publishEmpty(.staleIntent)\n", "            publishEmpty(.gateClosed)\n"))


@check("every empty publication goes through publishEmpty with a reason, and only publishEmpty writes no titles")
def _() -> None:
    empty_publication_contract(read(WRITER), read(PLAN))


@check("an empty publication without a reason, or one written outside publishEmpty, is refused")
def _() -> None:
    writer, plan = read(WRITER), read(PLAN)
    rejects(empty_publication_contract, changed(writer, "        publishEmpty(.explicitClear)\n",
                                                "        publishEmpty(.signedOut)\n"), plan)
    rejects(empty_publication_contract, changed(writer, "        publishEmpty(.explicitClear)\n",
                                                "        publish(TopShelfSnapshot.Content(items: [], recommended: [], "
                                                "layout: .rows, labels: nil), reason: \"clear\")\n"), plan)
    rejects(empty_publication_contract, changed(writer, "    /// The one empty publication.",
                                                "    @MainActor\n    private static func publish(_ items: [TopShelfSnapshot.Item]) "
                                                "{ _ = TopShelfSnapshot.writeResult(items) }\n\n    /// The one empty publication."),
            plan)
    rejects(empty_publication_contract, changed(writer, "        composeAndPublish(parts, ignoreCooldown: true)\n",
                                                "        publish(TopShelfSnapshot.Content(items: parts.continueWatching, "
                                                "recommended: parts.recommended, layout: .rows, labels: parts.labels), "
                                                "reason: \"active\")\n"), plan)


@check("an empty publication that keeps a folder its reason clears, or a poster cancel that wipes wide art, is refused")
def _() -> None:
    writer, plan = read(WRITER), read(PLAN)
    wipe = "        cancelWide(clear: TopShelfPlan.wipesWideFolder(onEmpty: reason, group: TopShelfSnapshot.appGroupSource))\n"
    rejects(empty_publication_contract, changed(writer, wipe, "        cancelWide(clear: false)\n"), plan)
    rejects(empty_publication_contract, changed(writer, "        cancelWarm(clearArtwork: true)\n" + wipe,
                                                "        cancelWarm(clearArtwork: false)\n" + wipe), plan)
    rejects(empty_publication_contract, changed(writer, "            TopShelfSnapshot.clearArtworkCache()\n        }\n",
                                                "            TopShelfSnapshot.clearArtworkCache()\n"
                                                "            TopShelfSnapshot.clearWideArtworkCache()\n        }\n"), plan)
    rejects(empty_publication_contract, changed(writer, "        wideFolderOwner = nil\n        TopShelfSnapshot.clearWideArtworkCache()\n",
                                                "        wideFolderOwner = nil\n"), plan)


@check("the recommended part is select's output, and the common list reads neither the hero cache nor a backdrop")
def _() -> None:
    composition_contract(read(WRITER))


@check("a recommended part from anything but select, or a common list that reads the viewer's focus, is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(composition_contract, changed(writer, "        return TopShelfPlan.select(",
                                          "        if gate.recommendations == .common { return (.catalogs, lists.catalogs) }\n"
                                          "        return TopShelfPlan.select("))
    rejects(composition_contract, changed(writer, "        case .common: titles = commonItems(picked.items)\n",
                                          "        case .common: titles = personalItems(picked.items, source: picked.source)\n"))
    rejects(composition_contract, changed(writer, "TopShelfPlan.select(forYou: lists.forYou, catalogs: lists.catalogs, "
                                                  "scope: gate.recommendations,",
                                          "TopShelfPlan.select(forYou: lists.forYou, catalogs: lists.catalogs, scope: .all,"))
    rejects(composition_contract, changed(writer, "                                  summary: bounded(title.summary, toScalars: "
                                                  "TopShelfSnapshot.maxSummaryScalars),\n",
                                          "                                  summary: bounded(title.summary ?? cachedHero(id: title.id, "
                                          "type: title.type)?.overview, toScalars: TopShelfSnapshot.maxSummaryScalars),\n"))
    rejects(composition_contract, changed(writer, "                                    routeHint: nil, supplied: nil, poster: item.poster)\n",
                                          "                                    routeHint: nil, supplied: cachedHero(id: item.id, "
                                          "type: item.type)?.backdrop, poster: item.poster)\n"))


@check("the writer localizes exactly the shelf strings and the string catalog holds them")
def _() -> None:
    strings_contract(read(WRITER), read(STRINGS))


@check("a shelf string the catalog lacks is refused")
def _() -> None:
    writer, catalog = read(WRITER), read(STRINGS)
    rejects(strings_contract, changed(writer, "String(localized: \"Up Next\")", "String(localized: \"Next Up\")"), catalog)
    parsed = json.loads(catalog)
    del parsed["strings"]["Recommended for You"]
    rejects(strings_contract, writer, json.dumps(parsed))


@check("the sliced declarations, the signer selection lines and both private poster commit guards remain")
def _() -> None:
    shelf_markers_contract(read(WRITER))


@check("a renamed sliced declaration, decoration inside one, a third commit guard or a long dash is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(shelf_markers_contract, changed(writer, "private static func shelfPoster(", "private static func shelfPosterURL("))
    rejects(shelf_markers_contract, changed(writer, "                poster: shelfPoster($0.poster, source: source),\n",
                                            "                poster: shelfPoster($0.poster, source: source),\n"
                                            "                context: String(localized: \"Continue Watching\"),\n"))
    rejects(shelf_markers_contract, changed(writer, "                  let current = lastPrivatePublished else { return }\n",
                                            "                  let current = lastPrivatePublished else { return }\n"
                                            "            _ = " + COMMIT_GUARD + "context: context, sessionID: sessionID,\n"
                                            "                core: CoreBridge.shared, profiles: ProfileStore.shared)\n"))
    rejects(shelf_markers_contract, changed(writer, "Continue Watching \u00b7 \\(minutes) min left",
                                            "Continue Watching \u2014 \\(minutes) min left"))


@check("the writer reads no catalog key, add-on name or row title")
def _() -> None:
    catalog_names_contract(read(WRITER))


@check("a writer that reads an add-on name or a built-in row's title is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(catalog_names_contract, changed(writer, "        let hidden = CatalogPrefsStore.hidden()\n",
                                            "        let hidden = CatalogPrefsStore.hidden()\n"
                                            "        _ = core.allCatalogs.map(\\.addonName)\n"))
    rejects(catalog_names_contract, changed(writer, "        let films = rows.first",
                                            "        _ = rows.first?.title\n        let films = rows.first"))


@check("the window shell publishes on leaving and calls sceneDidBecomeActive on becoming active")
def _() -> None:
    shell_contract(read(APP_SHELL))


@check("a shell without the background publication or the active call is refused")
def _() -> None:
    app = read(APP_SHELL)
    rejects(shell_contract, changed(app, "                    TopShelfSnapshotWriter.publishCurrent()\n", ""))
    rejects(shell_contract, changed(app, "                    " + SCENE_ACTIVE_CALL + "\n", ""))


@check("the player observer prefetches the playing title's wide image from the request's meta")
def _() -> None:
    prefetch_call_contract(read(ROOT_TAB))


@check("an observer that prefetches without the meta, or never, is refused")
def _() -> None:
    root = read(ROOT_TAB)
    rejects(prefetch_call_contract, changed(root, "                " + PREFETCH_CALL + "\n", ""))
    rejects(prefetch_call_contract, changed(root, "            syncShellCover()\n            // The title now playing",
                                            "            syncShellCover()\n            TopShelfSnapshotWriter"
                                            ".prefetchWideArtwork(type: \"movie\", id: \"\")\n            // The title now playing"))


@check("the wide-art pass is a detached utility task inside a background task it always ends")
def _() -> None:
    wide_lease_contract(read(WRITER))


@check("a pass that is not detached, starts without the background task, or does not end it is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(wide_lease_contract, changed(writer, "        let pass = " + WIDE_TASK + " {\n", "        let pass = Task {\n"))
    rejects(wide_lease_contract, changed(writer, "        let pass = " + WIDE_TASK + " {\n",
                                         "        let pass = Task.detached(priority: .background) {\n"))
    rejects(wide_lease_contract, changed(writer, "        " + LEASE_GUARD + "\n            lastWidePassEnded = Date()\n"
                                                 "            return\n        }\n", ""))
    expire = "            MainActor.assumeIsolated { () -> Void in lease.expire() }\n"
    rejects(wide_lease_contract, changed(writer, expire, "            MainActor.assumeIsolated { () -> Void in lease.finish() }\n"))
    rejects(wide_lease_contract, changed(writer, expire, "            Task { @MainActor in lease.expire() }\n"))
    rejects(wide_lease_contract, changed(writer, "            await lease.finish()\n", ""))
    rejects(wide_lease_contract, changed(writer, "        func expire() { worker?.cancel(); finish() }\n",
                                         "        func expire() { finish() }\n"))
    rejects(wide_lease_contract, changed(writer, "            if id != .invalid { app.endBackgroundTask(id); id = .invalid }\n",
                                         "            id = .invalid\n"))


@check("every wide store and commit checks the fence inside MainActor.run, and no image is fetched there")
def _() -> None:
    wide_fence_contract(read(WRITER))


@check("a commit outside MainActor.run or without the fence, or a fetch on the main actor, is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(wide_fence_contract, changed(writer, "await MainActor.run { () -> WideCommit in\n                commitWideFetch(",
                                         "await { () async -> WideCommit in\n                await commitWideFetch("))
    rejects(wide_fence_contract, changed(writer, "        " + OWNERSHIP_FIRST + "\n              let container = "
                                                 "TopShelfSnapshot.containerURL else { return .lost }\n        return "
                                                 "TopShelfSnapshot.commitWideArtwork(",
                                         "        guard let container = TopShelfSnapshot.containerURL else { return .lost }\n"
                                         "        return TopShelfSnapshot.commitWideArtwork("))
    fence = ("        guard isCurrentWide(generation: generation, prefetch: slots == nil),\n"
             "              ProfileStore.shared.activeID == profileID else { return false }\n")
    rejects(wide_fence_contract, changed(writer, fence, "        guard ProfileStore.shared.activeID == profileID else { return false }\n"))
    rejects(wide_fence_contract, changed(writer, fence, "        guard isCurrentWide(generation: generation, prefetch: slots == nil) "
                                                        "else { return false }\n"))
    rejects(wide_fence_contract, changed(writer, "        prefetch ? generation == widePrefetchGeneration : generation == wideGeneration\n",
                                         "        generation == wideGeneration\n"))
    rejects(wide_fence_contract, changed(writer, "        let gate = currentGate()\n        guard let slots else",
                                         "        let gate = TopShelfPlan.Gate(continueWatching: true, recommendations: .all)\n"
                                         "        guard let slots else"))
    rejects(wide_fence_contract, changed(writer, "    private static func fetchWithinBudget(",
                                         "    @MainActor\n    private static func fetchWithinBudget("))
    rejects(wide_fence_contract, changed(writer, "        " + GENERATION_FIRST + "\n        wideTask = nil\n",
                                         "        wideTask = nil\n"))


@check("a task removes only its own temporary file, named for its address")
def _() -> None:
    wide_files_contract(read(WRITER))


@check("a task that removes a final file or clears the folder, or a fetch into a final name, is refused")
def _() -> None:
    writer = read(WRITER)
    removal = "        try? FileManager.default.removeItem(at: temporary)\n"
    rejects(wide_files_contract, changed(writer, removal, removal + "        if let final = TopShelfSnapshot.wideArtworkURL("
                                         "for: address, in: temporary.deletingLastPathComponent()) { try? "
                                         "FileManager.default.removeItem(at: final) }\n"))
    rejects(wide_files_contract, changed(writer, removal, removal + "        TopShelfSnapshot.clearWideArtworkCache()\n"))
    rejects(wide_files_contract, changed(writer, "let temporary = TopShelfSnapshot.temporaryWideArtworkURL(for: address, in: prepared)",
                                         "let temporary = TopShelfSnapshot.wideArtworkURL(for: address, in: prepared)"))


@check("the pass and the prefetch start only for a local spotlight with the remote switch on and an open gate")
def _() -> None:
    wide_start_contract(read(WRITER))


@check("a pass or a prefetch that starts for a service source, rows, the switch off, a closed gate or a signer group is refused")
def _() -> None:
    writer = read(WRITER)
    pass_guard = "        guard requested == .spotlight, remoteOn, parts.continueWatchingIsLocal, !currentGate().isClosed,\n"
    for dropped in ("requested == .spotlight, ", "remoteOn, ", "parts.continueWatchingIsLocal, ", "!currentGate().isClosed,"):
        rejects(wide_start_contract, changed(writer, pass_guard, pass_guard.replace(dropped, "", 1)))
    rejects(wide_start_contract, changed(writer, "        guard group == .canonical || group == .dedicated,\n",
                                         "        guard group != .none,\n"))
    for dropped in ("              currentGate().continueWatching,\n", "              requestedLayout == .spotlight,\n",
                    "              remoteSpotlightOn,\n"):
        rejects(wide_start_contract, changed(writer, dropped, ""))
    rejects(wide_start_contract, changed(writer, "              publicationSnapshot(core: .shared, profiles: profiles)"
                                                 ".selection.source == .local else { return }\n",
                                         "              true else { return }\n"))
    rejects(wide_start_contract, changed(writer, "        composeAndPublish(parts, ignoreCooldown: true)\n",
                                         "        startWidePass(slots: parts.slots, profileID: parts.profileID)\n"))


@check("becoming active selects and clears nothing and writes only parts the same profile and gate own")
def _() -> None:
    scene_active_contract(read(WRITER))


@check("a scene-active path that selects, clears, ignores the gate or waits for the cooldown is refused")
def _() -> None:
    writer = read(WRITER)
    active = "        guard let parts = lastComposition, ownsComposition(parts) else { return }\n"
    rejects(scene_active_contract, changed(writer, active, active.replace(
        "else { return }", "else {\n            _ = publicationSnapshot(core: .shared, profiles: ProfileStore.shared)\n"
                           "            return\n        }")))
    rejects(scene_active_contract, changed(writer, active, active.replace("else { return }",
                                                                          "else { publishEmpty(.staleIntent); return }")))
    rejects(scene_active_contract, changed(writer, "        composeAndPublish(parts, ignoreCooldown: true)\n",
                                           "        composeAndPublish(parts, ignoreCooldown: false)\n"))
    rejects(scene_active_contract, changed(writer, " && currentGate() == parts.gate", ""))
    rejects(scene_active_contract, changed(writer, "        let requested = requestedLayout\n",
                                           "        let requested = requestedLayout\n"
                                           "        _ = publicationSnapshot(core: .shared, profiles: ProfileStore.shared)\n"))


# Home hands the shelf its For You titles, and the wide art that came with them

HOME = ROOT / "app/SourcesTV/HomeView.swift"
TMDB = ROOT / "app/SourcesShared/TMDBClient.swift"
FOR_YOU_SCRIPT = ROOT / "scripts/test-for-you-model.sh"
FOR_YOU_ROWS_TEST = ROOT / "app/Tests/ForYouRowsModelTests.swift"
FOR_YOU_SCRIPT_SOURCE = "scripts/test-for-you-model.sh"
FOR_YOU_RUN = "      - run: bash scripts/test-for-you-model.sh\n"
HANDOFF = "private struct TopShelfHandoff: ViewModifier"
HOME_BODY = "var body: some View {\n        homeForYouHandlers"
HOME_APPLIED = ("homeForYouHandlers .modifier(TopShelfHandoff(forYouRows: forYouRows, offer: { (rows: "
                "[ForYouRowsModel.Row]) -> Void in offerShelfRecommendations(rows: rows) }))")
HOME_CHAINS = ("private var homeSeedHandlers: some View", "private var homeHistoryHandlers: some View",
               "private var homeChangeHandlers: some View",
               "private var homeForYouHandlers: some View")
ROWS_TRIGGER = ".onChange(of: forYouRows.interestRows)"
ROWS_ACTION = ("(_: [ForYouRowsModel.Row], rows: [ForYouRowsModel.Row]) in offer(rows) "
               "TopShelfSnapshotWriter.publishAfterForYouSettles()")
SETTLE = "static func publishAfterForYouSettles() {"
SETTLE_BODY = ("pendingForYouPublish?.cancel() pendingForYouPublish = Task { @MainActor () -> Void in "
               "try? await Task.sleep(for: .seconds(forYouSettleDelay)) guard !Task.isCancelled else { return } "
               "pendingForYouPublish = nil publishCurrent() }")
SETTLE_DELAY = re.compile(r"private static let forYouSettleDelay: TimeInterval = (\d+(?:\.\d+)?)\n")
LOCK_TRIGGER = ".onChange(of: ProfileLock(pin: profiles.active?.pin, isKids: profiles.active?.isKids == true))"
SEED = "private func seed()"
SEED_ORDER = "offerShelfRecommendations(rows: forYouRows.interestRows) TopShelfSnapshotWriter.publishCurrent()"
HOME_OFFER = "private func offerShelfRecommendations(rows:"
HOME_CANDIDATE = "private static func shelfCandidate("
HOME_ROWS = "forYouRows.interestRowItems(from: rows, profileID: profiles.activeID,"
HOME_CANDIDATE_FIELDS = "background: TMDBClient.wideArtHint(for: preview.id), summary: nil, genre: nil, releaseInfo: nil"
OTHER_TITLES = ("topPicks", "becauseYouWatched", "traktRails", "simklRails", "mediaServerRails", "releaseCalendar",
                "collectionRows", "collectionsHub", "imported", "currentInterestItems", "interestRows", "core",
                "boardRows", "builtInCatalogRows", "libraryItems", "continueWatching", "cachedHero", "FocusedItemModel",
                "focusModel")
CATALOG_CANDIDATE = "private static func catalogCandidate("
OFFER_RECOMMENDATIONS = "static func offerRecommendations("
CATALOG_FIELDS = ("meta.description", "meta.genres", "meta.releaseInfo", "meta.background")
CURRENT_OFFER = ("let offer = TopShelfPlan.currentOffer(forYouOffer, madeFor: forYouOfferProfileID?.uuidString, "
                 "activeProfileID: profileID)")
TMDB_REGION = ("    static func ruleTitles(", "    // MARK: - Collections hub")
HINT_NAMES = ("rememberWideArtHint", "remembersWideArt", "wideArtHints", "WideArtHints", "backdropAddress")
HINT_READ = "static func wideArtHint(for id: String) -> String? {"
HINT_REMEMBER = "private static func rememberWideArtHint("
HINT_STORE = "private final class WideArtHints: @unchecked Sendable"
HINT_CAP = "static let maxWideArtHints = 256\n"
HINT_BOUND = "while order.count > TMDBClient.maxWideArtHints"
BACKDROP = "private static func backdropAddress("
RESOLVE_DETAILED = "private static func resolveRowsDetailed("
HINT_SITES = ("private static func parseDiscover(", "private static func discoverProviderPage(",
              "static func personTopTitles(")
REQUESTS = ("get", "getResult", "URLSession", "URLRequest", "Task", "await", "async", "resolveExternalID", "data")
LOCKED = "lock.lock() defer { lock.unlock() }"
IMAGE_HOST = "https://image.tmdb.org/t/p/"


def home_trigger_contract(home: str) -> None:
    """Home offers its For You rows from one `.onChange` in its own modifier, handing over the rows it was given.

    `.onChange` runs after the new rows are stored and is given them. A published projection delivers each value
    before it is stored, so a reader of the model there is one value behind and the last row is never offered. The
    modifier is applied once in `body`, nothing is added to Home's own handler chains, and every offer is followed by
    a publication. `seed()` offers before it publishes. A PIN or Kids change of the active profile publishes at once.
    The interest rows arrive one at a time, so an offer from the observer is published once they stop changing: each
    new row replaces the publication still waiting, and only the last one writes, saves and restarts anything.
    """
    code = scan(home, keep_literals=False)
    if "$interestRows" in code:
        raise ValueError("Home observes the published projection of the For You rows")
    if code.count(ROWS_TRIGGER) != 1:
        raise ValueError("Home does not offer its For You rows from exactly one .onChange")
    handoff = block(code, HANDOFF)
    if ROWS_TRIGGER not in handoff:
        raise ValueError("the For You rows are observed outside the hand-off modifier")
    start = handoff.index(ROWS_TRIGGER) + len(ROWS_TRIGGER)
    opening = handoff.index("{", start)
    if handoff[start:opening].strip() or squeeze(handoff[opening + 1:closing(handoff, opening)]) != ROWS_ACTION:
        raise ValueError("the rows observer does not hand over the rows it was given and then publish")
    if LOCK_TRIGGER not in handoff or squeeze(block(handoff, LOCK_TRIGGER)) != "TopShelfSnapshotWriter.publishCurrent()":
        raise ValueError("a PIN or Kids change of the active profile does not publish the shelf")
    writer = scan(read(WRITER), keep_literals=False)
    if squeeze(block(writer, SETTLE)) != SETTLE_BODY or not main_actor_function(writer, "publishAfterForYouSettles"):
        raise ValueError("a For You row does not replace the publication still waiting, on the main actor")
    delay = SETTLE_DELAY.search(read(WRITER))
    if delay is None or not 1 <= float(delay.group(1)) <= 2:
        raise ValueError("the For You rows are not given one to two seconds to settle")
    if len(calls(writer, "publishAfterForYouSettles")) != 0 or \
            [enclosing(writer, index) for index, _ in calls(writer, "pendingForYouPublish?.cancel")] != \
            ["publishAfterForYouSettles", "clear"]:
        raise ValueError("the waiting publication is started or cancelled somewhere else")
    if squeeze(block(code, HOME_BODY)) != HOME_APPLIED:
        raise ValueError("Home's body does not apply the hand-off modifier, or adds more than it")
    for chain in HOME_CHAINS:
        for name in ("TopShelfHandoff", "offerShelfRecommendations", "offerRecommendations", "interestRows"):
            if mentions(block(code, chain), name):
                raise ValueError(f"a Home handler chain reaches {name}")
    seed = block(code, SEED)
    if SEED_ORDER not in squeeze(seed):
        raise ValueError("seed does not offer the For You rows right before it publishes")
    offered = len(calls(code, "offerShelfRecommendations"))
    if offered != 2 or len(calls(seed, "offerShelfRecommendations")) != 1 or \
            len(calls(block(code, HOME_BODY), "offerShelfRecommendations")) != 1:
        raise ValueError("Home offers its rows from somewhere other than seed and the hand-off modifier")


def home_offer_contract(home: str) -> None:
    """The offer carries the active profile and the For You interest rows alone, each title as itself.

    No title from Top Picks, Because You Watched, a watchlist, a smart collection, Continue Watching, the library or
    the board reaches the writer from Home; the writer reads the built-in catalog itself. A title's wide art is the
    hint its own route left, read without a request, and it carries no text of its own.
    """
    code = scan(home, keep_literals=False)
    offered = calls(code, "TopShelfSnapshotWriter.offerRecommendations")
    if len(offered) != 1 or enclosing(code, offered[0][0]) != "offerShelfRecommendations":
        raise ValueError("Home offers titles to the shelf from somewhere other than its one hand-off")
    if not squeeze(offered[0][1]).startswith("profileID: profiles.activeID,"):
        raise ValueError("the offer does not carry the active profile")
    if HOME_ROWS not in squeeze(block(code, HOME_OFFER)):
        raise ValueError("the offered titles are not the rows handed in, owned by the active profile")
    for anchor in (HOME_OFFER, HOME_CANDIDATE):
        part = block(code, anchor)
        for name in OTHER_TITLES:
            if mentions(part, name):
                raise ValueError(f"the shelf hand-off reads {name}")
        if "watchlist" in part.lower():
            raise ValueError("the shelf hand-off reads a watchlist")
    if HOME_CANDIDATE_FIELDS not in squeeze(block(code, HOME_CANDIDATE)):
        raise ValueError("a For You title is offered with art or text other than its own route's")
    made = calls(code, "TopShelfPlan.RecommendationCandidate")
    if len(made) != 1 or enclosing(code, made[0][0]) != "shelfCandidate":
        raise ValueError("Home makes shelf candidates outside shelfCandidate")
    if mentions(code, "builtInCatalogRows"):
        raise ValueError("Home hands the shelf the built-in catalog")


def recommendation_sources_contract(writer: str) -> None:
    """The built-in catalog alone feeds the catalog source, with its records' own text, and both rail checks apply.

    `resolve` is given Home's offer and the built-in catalog list, nothing else. That list reads the board only
    through `builtInCatalogRows()` (the board itself only to see whether it has loaded), leaves out hidden catalogs,
    and gives each title its record's own description, genres, release information and background. Neither it nor
    the candidate it builds reads the focus hero, so nothing that feeds the common list does. The offer is kept with
    the profile it was made for and counts only for the active profile, and `select` is asked with the For You rail
    check and the catalog rail check.
    """
    code = scan(writer, keep_literals=False)
    built = calls(code, "builtInCatalogRows")
    if len(built) != 1 or enclosing(code, built[0][0]) != "builtInCatalogs":
        raise ValueError("the built-in catalog rows are read outside the built-in catalog list")
    catalogs, candidate = block(code, BUILT_IN_CATALOGS), block(code, CATALOG_CANDIDATE)
    for match in re.finditer(r"boardRows", catalogs):
        if not catalogs[match.end():].startswith(".isEmpty"):
            raise ValueError("the built-in catalog list reads board rows beside the built-in ones")
    if "CatalogPrefsStore.hidden()" not in catalogs:
        raise ValueError("the built-in catalog list keeps a catalog hidden since the board was built")
    for match in re.finditer(r"(?<![A-Za-z0-9_])catalogCandidate(?![A-Za-z0-9_])", code):
        if not code[:match.start()].endswith("func ") and enclosing(code, match.start()) != "builtInCatalogs":
            raise ValueError("a catalog candidate is built outside the built-in catalog list")
    for field in CATALOG_FIELDS:
        if field not in candidate:
            raise ValueError(f"a built-in title does not carry its record's own {field.split('.')[1]}")
    for part in (catalogs, candidate):
        for name in ("cachedHero", "FocusedItemModel", "hero", "backdrop"):
            if mentions(part, name):
                raise ValueError(f"the built-in catalog list reads {name}")
    resolved = calls(code, "TopShelfPlan.resolve")
    if len(resolved) != 1 or not squeeze(resolved[0][1]).startswith("forYou: offer, catalogs: builtInCatalogs(),"):
        raise ValueError("resolve is given lists other than Home's offer and the built-in catalog")
    if "forYouOfferProfileID = profileID" not in squeeze(block(code, OFFER_RECOMMENDATIONS)):
        raise ValueError("Home's offer is not kept with the profile it was made for")
    chosen = squeeze(block(code, RECOMMENDED_CANDIDATES))
    if CURRENT_OFFER not in chosen:
        raise ValueError("Home's offer counts without being matched to the active profile")
    allowed = re.search(r"let forYouAllowed = (.*?) return TopShelfPlan\.select\(", chosen)
    if not allowed or "!rails.isHidden(.forYou)" not in allowed.group(1):
        raise ValueError("For You titles are allowed with the For You rail hidden")
    selected = squeeze(calls(block(code, RECOMMENDED_CANDIDATES), "TopShelfPlan.select")[0][1])
    if "forYouAllowed: forYouAllowed" not in selected or "catalogsAllowed: !rails.isHidden(.addonCatalogs)" not in selected:
        raise ValueError("select is not asked with both rail checks")


def tmdb_region(tmdb: str) -> str:
    """The part of TMDBClient.swift from the For You rows to the provider pages, which holds the wide-art hint."""
    start, end = TMDB_REGION
    if tmdb.count(start) != 1 or tmdb.count(end) != 1 or tmdb.index(start) > tmdb.index(end):
        raise ValueError("the For You rows and the provider pages are no longer where this contract reads them")
    return tmdb[tmdb.index(start):tmdb.index(end)]


def tmdb_hint_contract(tmdb: str) -> None:
    """A For You title's wide-art hint comes from a response already fetched, kept in one bounded, locked map.

    At each place rows are read, the hint is the backdrop path of the same result object that gave the poster, on
    the same image host. It is remembered only for the previews a For You route returns, and nothing in the hint
    asks for anything. One lock guards the map, which keeps at most 256 titles. TMDBClient is shared by every Apple
    app; the hint uses Foundation alone.
    """
    region = tmdb_region(tmdb)
    for name in HINT_NAMES:
        if tmdb.count(name) != region.count(name):
            raise ValueError(f"{name} is used outside the rows the For You routes resolve")
    code, text = scan(region, keep_literals=False), scan(region, keep_literals=True)
    if code.count(HINT_READ) != 1 or HINT_CAP not in code:
        raise ValueError("the hint is not read through wideArtHint(for:) with a bound of 256 titles")
    store = block(code, HINT_STORE)
    held = functions(store)
    if len(held) < 2 or any(not squeeze(store[opening + 1:end]).startswith(LOCKED) for _, opening, end in held):
        raise ValueError("the hint map is touched without its lock")
    if HINT_BOUND not in squeeze(store):
        raise ValueError("the hint map is not kept within its bound")
    for anchor in (HINT_READ, HINT_REMEMBER, BACKDROP, HINT_STORE):
        for name in REQUESTS:
            if mentions(block(code, anchor), name):
                raise ValueError(f"the wide-art hint reaches {name}")
    remembered = calls(code, "rememberWideArtHint")
    if len(remembered) != 1 or enclosing(code, remembered[0][0]) != "resolveRowsDetailed" or \
            "rememberWideArtHint(" not in block(block(code, RESOLVE_DETAILED), "if remembersWideArt {"):
        raise ValueError("a hint is remembered other than for the previews a For You route returns")
    asking = sorted(enclosing(code, index) for index, argument in calls(code, "resolveRows")
                    if "remembersWideArt: true" in argument)
    if asking != ["personTopTitles", "ruleTitles"] or \
            any("remembersWideArt: true" in argument for _, argument in calls(code, "resolveRowsDetailed")):
        raise ValueError("a route other than the For You rows remembers wide art")
    for site in HINT_SITES:
        body = block(text, site)
        poster = re.findall(r"([A-Za-z_]+)\[\"poster_path\"\] as\? String\)\.map \{ \"" + re.escape(IMAGE_HOST), body)
        backdrop = re.findall(r"backdropAddress\(([A-Za-z_]+)\[\"backdrop_path\"\]\)", body)
        if len(poster) != 1 or poster != backdrop:
            raise ValueError(f"{site.split()[-1]} does not take the backdrop from the result that gave the poster")
    if f'return "{IMAGE_HOST}w1280\\(path)"' not in block(text, BACKDROP):
        raise ValueError("the hint is not an address on the image host that served the poster")


def for_you_test_contract(script: str, test: str, workflow: str) -> None:
    """The For You model test builds the real rows model, checks the hand-off on the last delivery, and CI runs it."""
    for needed in ("set -euo pipefail", "grep -q 'static func validateForYouField'",
                   'cp "$dir/preview.swift" app/SourcesShared/ForYouRowsModel.swift "$dir/rows/"',
                   'cp app/Tests/ForYouRowsModelTests.swift "$dir/rows/main.swift"', '\n  "$dir/$target/run"\n'):
        if needed not in script:
            raise ValueError(f"the For You model script no longer holds {needed!r}")
    code = scan(test, keep_literals=True)
    sink = re.search(r"\.\$interestRows\.dropFirst\(\)\.sink \{ \(rows: \[ForYouRowsModel\.Row\]\) in\s*"
                     r"handedOver\.append\(landing\.interestRowItems\(from: rows,", code)
    if not sink or 'expect(handedOver.last == finalRows, "the final delivery hands the final rows to the shelf")' not in code:
        raise ValueError("the rows test does not check the hand-off on the last delivery of the rows")
    if workflow.count(PATH_FILTER.format(FOR_YOU_SCRIPT_SOURCE)) != 2:
        raise ValueError("the workflow does not list the For You model script under both of its path filters")
    lines = workflow.split("\n")
    runs = [i for i, line in enumerate(lines) if line + "\n" == FOR_YOU_RUN]
    beside = [i for i, line in enumerate(lines) if line + "\n" == RUN_LINE.format(THIS_CONTRACT)]
    if len(runs) != 1 or len(beside) != 1 or lines[runs[0] + 1] != lines[beside[0] + 1]:
        raise ValueError("the workflow does not run the For You model script once, under this contract's condition")


@check("Home offers its For You rows from one .onChange in its own modifier and publishes on a PIN or Kids change")
def _() -> None:
    home_trigger_contract(read(HOME))


@check("a Home that offers from the published projection, reads the rows back, or skips the PIN observer is refused")
def _() -> None:
    home = read(HOME)
    trigger = "            " + ROWS_TRIGGER + " { (_: [ForYouRowsModel.Row], rows: [ForYouRowsModel.Row]) in\n"
    rejects(home_trigger_contract, changed(home, trigger,
                                           "            .onReceive(forYouRows.$interestRows) { (rows: [ForYouRowsModel.Row]) in\n"))
    rejects(home_trigger_contract, changed(home, "                offer(rows)\n", "                offer(forYouRows.interestRows)\n"))
    rejects(home_trigger_contract, changed(home, "                offer(rows)\n                TopShelfSnapshotWriter.publishAfterForYouSettles()\n",
                                           "                offer(rows)\n"))
    rejects(home_trigger_contract, changed(home, "                TopShelfSnapshotWriter.publishAfterForYouSettles()\n",
                                           "                TopShelfSnapshotWriter.publishCurrent()\n"))
    rejects(home_trigger_contract, changed(home, "        .onChange(of: forYou.interests) { refreshForYou() }\n",
                                           "        .onChange(of: forYou.interests) { refreshForYou() }\n        " + ROWS_TRIGGER +
                                           " { offerShelfRecommendations(rows: forYouRows.interestRows) }\n"))
    rejects(home_trigger_contract, changed(home, "            " + LOCK_TRIGGER + " {\n                "
                                                 "TopShelfSnapshotWriter.publishCurrent()\n            }\n", ""))
    rejects(home_trigger_contract, changed(home, "        offerShelfRecommendations(rows: forYouRows.interestRows)\n"
                                                 "        TopShelfSnapshotWriter.publishCurrent()\n",
                                           "        TopShelfSnapshotWriter.publishCurrent()\n"
                                           "        offerShelfRecommendations(rows: forYouRows.interestRows)\n"))
    rejects(home_trigger_contract, changed(home, "        homeForYouHandlers\n            .modifier(", "        homeForYouHandlers\n"
                                           "            .onAppear { }\n            .modifier("))


@check("the offer carries the active profile and the For You rows alone, each with its own route's art")
def _() -> None:
    home_offer_contract(read(HOME))


@check("an offer without the profile, with another rail's titles, the stored rows or focus text is refused")
def _() -> None:
    home = read(HOME)
    rejects(home_offer_contract, changed(home, "        TopShelfSnapshotWriter.offerRecommendations(profileID: profiles.activeID,\n",
                                         "        TopShelfSnapshotWriter.offerRecommendations(profileID: nil,\n"))
    rows = "        let titles = forYouRows.interestRowItems(from: rows, profileID: profiles.activeID, interests: forYou.interests)\n"
    rejects(home_offer_contract, changed(home, rows, rows.replace("interests: forYou.interests)",
                                                                  "interests: forYou.interests) + [topPicks.items]")))
    rejects(home_offer_contract, changed(home, rows, rows.replace("from: rows,", "from: forYouRows.interestRows,")))
    rejects(home_offer_contract, changed(home, rows, rows.replace("interests: forYou.interests)",
                                                                  "interests: forYou.interests) + [traktRails.watchlistItems]")))
    rejects(home_offer_contract, changed(home, "background: TMDBClient.wideArtHint(for: preview.id), summary: nil,",
                                         "background: TMDBClient.wideArtHint(for: preview.id), "
                                         "summary: FocusedItemModel.cachedHero(for: preview.id)?.overview,"))
    rejects(home_offer_contract, changed(home, "        offerShelfRecommendations(rows: forYouRows.interestRows)\n",
                                         "        offerShelfRecommendations(rows: forYouRows.interestRows)\n"
                                         "        TopShelfSnapshotWriter.offerRecommendations(profileID: profiles.activeID, "
                                         "forYou: .answered([]))\n"))


@check("the built-in catalog alone feeds the catalog source, with its records' own text, under both rail checks")
def _() -> None:
    recommendation_sources_contract(read(WRITER))


@check("a catalog source from other rows or the focus hero, a lost offer owner or a missing rail check is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(recommendation_sources_contract, changed(writer, "        let films = rows.first",
                                                     "        let other = core.boardRows.first?.items ?? []\n"
                                                     "        let films = rows.first"))
    rejects(recommendation_sources_contract, changed(writer, "summary: bounded(meta.description, toScalars:",
                                                     "summary: bounded(FocusedItemModel.cachedHero(for: meta.id)?.overview, "
                                                     "toScalars:"))
    rejects(recommendation_sources_contract, changed(writer, "                                             background: "
                                                             "meta.background,\n",
                                                     "                                             background: nil,\n"))
    rejects(recommendation_sources_contract, changed(writer, "catalogsAllowed: !rails.isHidden(.addonCatalogs),",
                                                     "catalogsAllowed: true,"))
    rejects(recommendation_sources_contract, changed(writer, "let forYouAllowed = !rails.isHidden(.forYou) && ",
                                                     "let forYouAllowed = "))
    rejects(recommendation_sources_contract, changed(writer, "catalogs: builtInCatalogs(), retained:",
                                                     "catalogs: .answered([]), retained:"))
    rejects(recommendation_sources_contract, changed(writer, "        forYouOfferProfileID = profileID\n", ""))


@check("a For You title's wide-art hint comes from its own response, in one bounded locked map that asks nothing")
def _() -> None:
    tmdb_hint_contract(read(TMDB))


@check("a hint map without its lock or bound, filled by another route or another object, or that asks, is refused")
def _() -> None:
    tmdb = read(TMDB)
    rejects(tmdb_hint_contract, changed(tmdb, "        func address(for id: String) -> String? {\n            lock.lock()\n"
                                              "            defer { lock.unlock() }\n",
                                        "        func address(for id: String) -> String? {\n"))
    rejects(tmdb_hint_contract, changed(tmdb, HINT_BOUND, "while order.count > Int.max"))
    rejects(tmdb_hint_contract, changed(tmdb, "limit: limit, providerFallback: true).items",
                                        "limit: limit, providerFallback: true, remembersWideArt: true).items"))
    rejects(tmdb_hint_contract, changed(tmdb, "        wideArtHints.address(for: id)\n",
                                        "        Task { _ = await get(\"/find/\\(id)\") }\n        return wideArtHints.address(for: id)\n"))
    rejects(tmdb_hint_contract, changed(tmdb, "            return (id, media, name, poster, backdropAddress(r[\"backdrop_path\"]))\n"
                                              "        }\n    }\n\n    /// The 16:9",
                                        "            return (id, media, name, poster, backdropAddress(obj[\"backdrop_path\"]))\n"
                                        "        }\n    }\n\n    /// The 16:9"))
    rejects(tmdb_hint_contract, changed(tmdb, '        return "https://image.tmdb.org/t/p/w1280\\(path)"\n',
                                        '        return "https://images.metahub.space/background/big\\(path)"\n'))
    rejects(tmdb_hint_contract, changed(tmdb, "        let bd = results.compactMap { $0[\"backdrop_path\"] as? String }.first\n"
                                              "        return bd.map { \"https://image.tmdb.org/t/p/w780\\($0)\" }\n    }\n\n"
                                              "    /// A representative 16:9 backdrop for a Discover card",
                                        "        let bd = results.compactMap { $0[\"backdrop_path\"] as? String }.first\n"
                                        "        _ = wideArtHints\n"
                                        "        return bd.map { \"https://image.tmdb.org/t/p/w780\\($0)\" }\n    }\n\n"
                                        "    /// A representative 16:9 backdrop for a Discover card"))


@check("the For You model test checks the hand-off on the last delivery and the workflow runs it")
def _() -> None:
    for_you_test_contract(read(FOR_YOU_SCRIPT), read(FOR_YOU_ROWS_TEST), read(WORKFLOW))


@check("a For You model test that is never run, never built from the real model, or never checks the last delivery is refused")
def _() -> None:
    script, test, workflow = read(FOR_YOU_SCRIPT), read(FOR_YOU_ROWS_TEST), read(WORKFLOW)
    rejects(for_you_test_contract, script, test, changed(workflow, FOR_YOU_RUN, FOR_YOU_RUN.replace("- run: ", "# - run: ")))
    listed = PATH_FILTER.format(FOR_YOU_SCRIPT_SOURCE)
    rejects(for_you_test_contract, script, test, workflow.replace(listed, "", 1))
    rejects(for_you_test_contract, changed(script, '  "$dir/$target/run"\n', "  true\n"), test, workflow)
    rejects(for_you_test_contract, changed(script, 'cp "$dir/preview.swift" app/SourcesShared/ForYouRowsModel.swift "$dir/rows/"',
                                           'cp "$dir/preview.swift" "$dir/rows/"'), test, workflow)
    rejects(for_you_test_contract, script, changed(test, "landing.interestRowItems(from: rows,",
                                                   "landing.interestRowItems(from: landing.interestRows,"), workflow)


# The shelf's settings on Apple TV

SETTINGS = ROOT / "app/SourcesTV/SettingsView.swift"
BACKUP = ROOT / "app/SourcesShared/SettingsBackup.swift"
WRITER_SOURCE = "app/SourcesTV/TopShelfSnapshotWriter.swift"
BACKUP_SOURCE = "app/SourcesShared/SettingsBackup.swift"
TV_SOURCES = "app/SourcesTV/"
SHELF_KEYS = ("showRecommendedKey", "styleKey", "pinOptInSaltKey", "pinnedProfileVisibleKeyPrefix", "trailerLedgerKey")
SYNCED_KEYS = ("showKey", "showRecommendedKey", "styleKey")
DEVICE_LOCAL_KEYS = ("pinOptInSaltKey", "trailerLedgerKey")
DEVICE_LOCAL_PREFIXES = ("pinnedProfileVisibleKeyPrefix",)
LOCAL_KEYS_LIST = "static let deviceLocalKeys: Set<String> = ["
LOCAL_PREFIXES_LIST = "static let deviceLocalKeyPrefixes: [String] = ["
APPEARANCE = "private var appearanceSection: some View"
TOP_SHELF_SETTINGS = "private var topShelfSettings: some View"
SHIPS_TOP_SHELF = "private static let shipsTopShelf = TopShelfSnapshot.topShelfBundle(for: .main) != nil"
SHIPPED_BRANCH = "if Self.shipsTopShelf {"
PIN_BRANCH = "if profiles.active?.hasPin == true {"
CW_LABEL = "Continue Watching on the TV Home screen"
RECOMMENDED_LABEL = "Recommended on the TV Home screen"
STYLE_LABEL = "TV Home screen style"
PIN_LABEL = "Show this profile on the TV Home screen"
CW_CAPTION = ("Puts what you are part-way through on the Apple TV Home screen, above the apps, so it is one press "
              "away. Hide it to keep your viewing off that screen.")
RECOMMENDED_CAPTION = ("Adds titles from your For You interests, or from the built-in catalog, next to what you are "
                       "watching. They show on the Apple TV Home screen without opening VortX, where anyone in the room "
                       "can see them. Kids profiles never show these.")
STYLE_CAPTION = ("Spotlight shows one large title at a time with wide artwork. Rows shows posters in a line with a "
                 "progress stripe. VortX uses Rows by itself whenever it does not have wide artwork for your titles.")
PIN_CAPTION = ("This profile has a PIN, and the TV Home screen is visible without it. VortX keeps this profile off that "
               "screen unless you choose Show. Changing or removing the PIN turns this off again.")
LITE_LINE = "The TV Home screen shelf is part of VortX. VortX Lite does not include it."
STYLE_CHOICES = ("Spotlight", "Rows")
NEW_SETTINGS_STRINGS = (RECOMMENDED_LABEL, RECOMMENDED_CAPTION, STYLE_LABEL, STYLE_CAPTION, PIN_LABEL, PIN_CAPTION,
                        LITE_LINE) + STYLE_CHOICES
SETTINGS_STORAGE = ("@AppStorage(TopShelfSnapshotWriter.showKey) private var topShelfCWStored: Bool?",
                    "@AppStorage(TopShelfSnapshotWriter.showRecommendedKey) private var topShelfRecommended: Bool?",
                    "@AppStorage(TopShelfSnapshotWriter.styleKey) private var topShelfStyle = "
                    "TopShelfSnapshot.Layout.spotlight.rawValue")
RECOMMENDED_GET = ('() -> String in TopShelfPlan.effectiveShowRecommended(stored: topShelfRecommended, '
                   'showContinueWatchingStored: topShelfCWStored) ? "1" : "0"')
PIN_GET = ('() -> String in _ = topShelfPinRevision return TopShelfSnapshotWriter.isPinnedProfileVisible('
           'profiles.activeID) ? "1" : "0"')
PIN_SET = ('(choice: String) -> Void in TopShelfSnapshotWriter.setPinnedProfileVisible(choice == "1", '
           'profileID: profiles.activeID) topShelfPinRevision &+= 1 TopShelfSnapshotWriter.publishCurrent()')
PUBLISH = "TopShelfSnapshotWriter.publishCurrent()"
VARIANT_WORDS = re.compile(r"(?i)(?<![A-Za-z0-9])(?:full|lite|pro|plus|premium|max|basic)(?![A-Za-z0-9])")
LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')
INSTALL_SETTINGS = "private static func installSettingsObserver()"
CURRENT_SETTINGS = "private static func currentSettings()"
SHELF_SETTINGS = "private struct ShelfSettings: Equatable"
SETTINGS_OBSERVER = ("guard !settingsObserverInstalled else { return } settingsObserverInstalled = true "
                     "NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, "
                     "queue: .main) { _ in MainActor.assumeIsolated { () -> Void in guard !settingsCheckPending else "
                     "{ return } settingsCheckPending = true let check: @Sendable () -> Void = { () -> Void in "
                     "MainActor.assumeIsolated { () -> Void in settingsCheckPending = false forgetStalePinOptIns() "
                     "guard let used = "
                     "lastSettings, used != currentSettings() || lastComposition?.catalogAccess?.isCurrent == false "
                     "else { return } publishCurrent() } } "
                     "DispatchQueue.main.async(execute: check) } }")
GATE_INPUT = "let input = gateInput(profiles: profiles)"
RECORD_SETTINGS = "lastSettings = ShelfSettings(gate: input, style: requestedLayout)"
GATE_FROM_INPUT = "let gate = TopShelfPlan.gate(input)"
PIN_VISIBLE = "static func isPinnedProfileVisible("
FORGET_STALE = "private static func forgetStalePinOptIns()"
SET_PIN_VISIBLE = "static func setPinnedProfileVisible("
PIN_SALT = "private static func pinOptInSalt()"


def app_sources() -> Dict[str, str]:
    """Every Swift source the apps and the extension compile, by its path from the repository root."""
    return {path.relative_to(ROOT).as_posix(): read(path) for path in sorted(ROOT.glob("app/Sources*/**/*.swift"))}


def writer_key(writer: str, name: str) -> str:
    """The value of the one `static let <name> = "..."` declaration of the writer."""
    found = re.findall(rf'static let {name} = "([^"]+)"', scan(writer, keep_literals=True))
    if len(found) != 1:
        raise ValueError(f"the writer does not declare {name} exactly once")
    return found[0]


def list_literals(code: str, anchor: str) -> List[str]:
    """The string literals of the one array or set literal that opens with `anchor`, in comment-free code."""
    if code.count(anchor) != 1:
        raise ValueError(f"expected exactly one {anchor!r}")
    opening = code.index(anchor) + len(anchor) - 1
    return LITERAL.findall(code[opening:closing(code, opening, "[]")])


def shelf_keys_contract(writer: str, settings: str, sources: Dict[str, str]) -> None:
    """Each shelf key is typed once, in the writer, and every other tvOS source refers to it by name.

    The settings screen reads the two synced settings through the writer's constants. A tvOS file that types a key
    again can drift from the one the writer reads. No source outside tvOS names a shelf key, except the sync lists
    in `SettingsBackup.swift`, which every platform compiles and which keep the device-local ones off the account:
    the iPhone, iPad and Mac apps have no Top Shelf and gain no row for it.
    """
    for name in SHELF_KEYS:
        value = writer_key(writer, name)
        quoted = '"' + value + ('' if value.endswith(".") else '"')
        if writer.count(quoted) != 1:
            raise ValueError(f"the writer types {value!r} more than once")
        for path, text in sources.items():
            if path == WRITER_SOURCE or quoted not in text:
                continue
            if path.startswith(TV_SOURCES):
                raise ValueError(f"{path} types the shelf key {value!r} instead of naming the writer's constant")
            if path != BACKUP_SOURCE:
                raise ValueError(f"{path}, outside tvOS, names the shelf key {value!r}")
    storage = squeeze(scan(settings, keep_literals=False))
    for line in SETTINGS_STORAGE:
        if squeeze(line) not in storage:
            raise ValueError(f"the settings screen does not store through {line!r}")


def backup_contract(writer: str, backup: str) -> None:
    """The salt and every profile's opt-in stay on this device; the two new settings sync like the existing one.

    The salt and the opt-in markers describe this Apple TV only, and an opt-in that travelled would put a PIN profile
    on another television's Home screen. The show and style settings are the viewer's choices and sync, so two Apple
    TVs on one account agree.
    """
    code = scan(backup, keep_literals=True)
    local = set(list_literals(code, LOCAL_KEYS_LIST))
    prefixes = list_literals(code, LOCAL_PREFIXES_LIST)
    for name in DEVICE_LOCAL_KEYS:
        if writer_key(writer, name) not in local:
            raise ValueError(f"{name} is not in deviceLocalKeys")
    for name in DEVICE_LOCAL_PREFIXES:
        if writer_key(writer, name) not in prefixes:
            raise ValueError(f"{name} is not in deviceLocalKeyPrefixes")
    for name in SYNCED_KEYS:
        value = writer_key(writer, name)
        if value in local or any(value.startswith(prefix) for prefix in prefixes):
            raise ValueError(f"the synced setting {name} is kept device-local")


def binding_closures(text: str, label: str) -> Tuple[str, str]:
    """The get and the set closure of the one choice row labelled `label`, read from text that keeps literals."""
    anchor = f'choiceRow(String(localized: "{label}")'
    if text.count(anchor) != 1:
        raise ValueError(f"expected exactly one choice row labelled {label!r}")
    opening = text.index(anchor) + len("choiceRow")
    call = text[opening:closing(text, opening, "()") + 1]
    parts: List[str] = []
    for name in ("get:", "set:"):
        if call.count(name) != 1:
            raise ValueError(f"the row {label!r} has no single {name} closure")
        start = call.index("{", call.index(name))
        parts.append(call[start + 1:closing(call, start)])
    return parts[0], parts[1]


def branches(body: str) -> Tuple[str, str]:
    """The two branches of the one `if Self.shipsTopShelf { } else { }` that makes up `body`."""
    if not body.strip().startswith(SHIPPED_BRANCH):
        raise ValueError("the shelf settings are not one choice between the shelf's rows and the VortX Lite line")
    opening = body.index("{", body.index(SHIPPED_BRANCH))
    end = closing(body, opening)
    rest = body[end + 1:].strip()
    if not rest.startswith("else {"):
        raise ValueError("the shelf settings have no line for an app without the shelf")
    other = rest.index("{")
    finish = closing(rest, other)
    if rest[finish + 1:].strip():
        raise ValueError("the shelf settings show something beside the choice between rows and the VortX Lite line")
    return body[opening + 1:end], rest[other + 1:finish]


def product_words_contract(text: str) -> None:
    """`text` holds no long dash and names no product but VortX and VortX Lite, and no variant word."""
    for dash in LONG_DASHES:
        if dash in text:
            raise ValueError(f"a shelf setting holds a long dash: {text!r}")
    rest = re.sub(r"VortX Lite(?![A-Za-z0-9])", " ", text)
    if re.search(r"VortX[A-Za-z0-9]", rest):
        raise ValueError(f"a shelf setting names a product other than VortX and VortX Lite: {text!r}")
    rest = re.sub(r"VortX(?![A-Za-z0-9])", " ", rest)
    if VARIANT_WORDS.search(rest):
        raise ValueError(f"a shelf setting uses a variant word: {text!r}")


def settings_rows_contract(settings: str, catalog: str) -> None:
    """The shelf's rows, their captions and the VortX Lite line, exactly as the design gives them.

    VortX shows four rows: Continue Watching, Recommended, the style and, only while the active profile has a PIN,
    that profile's own choice. VortX Lite ships no extension and shows one line saying so instead of controls that
    would do nothing. Every row publishes from its setter, so nothing is chained on a section body. The recommended
    row reads the plan's default, which follows a Hide already stored for Continue Watching. The PIN row reads the
    active profile inside both of its closures, because the shell is mounted once and a value captured when this
    view was made could address the previous profile's choice. The strings are in the string catalog.
    """
    text, code = scan(settings, keep_literals=True), scan(settings, keep_literals=False)
    if SHIPS_TOP_SHELF not in squeeze(code):
        raise ValueError("the settings screen does not decide the shelf rows by whether the app ships the extension")
    if len(calls(code, "topShelfBundle")) != 1:
        raise ValueError("the settings screen asks for the extension's bundle more than once")
    search = block(text, "private func settingsSearchPage(")
    admitted = block(search, "if isSearching, settingsSearch?.admits(destination) == true")
    shortcut = 'case .topShelf: searchControl { section("Appearance") { topShelfSettings } }'
    if (block(code, APPEARANCE).count("topShelfSettings") != 1 or code.count("topShelfSettings") != 3
            or squeeze(admitted).count(shortcut) != 1):
        raise ValueError("one Appearance row and its admitted search shortcut must share the shelf settings")
    body = block(text, TOP_SHELF_SETTINGS)
    shipped, lite = branches(body)
    if LITERAL.findall(lite) != [LITE_LINE] or mentions(lite, "choiceRow") or mentions(lite, "Binding"):
        raise ValueError("an app without the shelf shows something other than the one VortX Lite line")
    for literal in LITERAL.findall(body):
        product_words_contract(literal)
    for label in (CW_LABEL, RECOMMENDED_LABEL, STYLE_LABEL, PIN_LABEL):
        if text.count('"' + label + '"') != 1 or f'choiceRow(String(localized: "{label}")' not in shipped:
            raise ValueError(f"the row {label!r} is missing, or shown outside the shelf settings")
    for caption in (CW_CAPTION, RECOMMENDED_CAPTION, STYLE_CAPTION, PIN_CAPTION):
        if text.count('"' + caption + '"') != 1 or f'Text("{caption}")' not in shipped:
            raise ValueError(f"the caption {caption[:40]!r} is not shown verbatim, once, under its row")
    for choice in STYLE_CHOICES:
        if f'String(localized: "{choice}")' not in shipped:
            raise ValueError(f"the style row has no localized choice {choice!r}")
    if shipped.count(PIN_BRANCH) != 1:
        raise ValueError("the PIN row is not shown only while the active profile has a PIN")
    pin = block(shipped, PIN_BRANCH)
    if f'choiceRow(String(localized: "{PIN_LABEL}")' not in pin or f'Text("{PIN_CAPTION}")' not in pin:
        raise ValueError("the PIN row is shown while the active profile has no PIN")
    for label in (CW_LABEL, RECOMMENDED_LABEL, STYLE_LABEL, PIN_LABEL):
        if PUBLISH not in binding_closures(shipped, label)[1]:
            raise ValueError(f"the row {label!r} does not publish from its setter")
    get, put = binding_closures(shipped, RECOMMENDED_LABEL)
    if squeeze(get) != RECOMMENDED_GET or not re.search(r"\btopShelfRecommended\s*=", put):
        raise ValueError("the recommended row does not read the plan's default or does not store its choice")
    get, put = binding_closures(shipped, STYLE_LABEL)
    if "TopShelfSnapshot.Layout.rows.rawValue" not in get or not re.search(r"\btopShelfStyle\s*=", put):
        raise ValueError("the style row does not read and store the layout the writer reads")
    get, put = binding_closures(shipped, PIN_LABEL)
    if squeeze(get) != PIN_GET or squeeze(put) != PIN_SET:
        raise ValueError("the PIN row does not read the active profile inside both of its closures")
    for name in ("onChange", "onReceive", "task", "onAppear"):
        if re.search(rf"\.\s*{name}\s*\(", scan(body, keep_literals=False)):
            raise ValueError(f"the shelf settings chain .{name} instead of publishing from their setters")
    if re.search(r"\.\s*(?:onChange|onReceive)\s*\(\s*(?:of:\s*)?topShelf", code):
        raise ValueError("a shelf setting is observed by a chained modifier")
    strings = json.loads(catalog)["strings"]
    for key in NEW_SETTINGS_STRINGS:
        if key not in strings:
            raise ValueError(f"the string catalog has no entry for {key[:40]!r}")


def settings_observer_contract(writer: str) -> None:
    """A change to the effective settings while the app runs republishes, and nothing else does.

    The observer is delivered on the main queue and compares once per burst: the first write of a turn schedules
    one comparison for the next turn of the main queue, and every other write until then adds nothing. It compares
    the whole gate input and the requested layout with what the last publication recorded. A previously used
    catalog whose access has been revoked also needs a fresh publication. A write a publication makes itself,
    such as the one store of a derived Hide, is compared after that publication recorded what it used and
    cannot publish again, nested inside it or after it.
    """
    code = scan(writer, keep_literals=False)
    if not main_actor_function(code, "installSettingsObserver"):
        raise ValueError("the settings observer is not installed on the main actor")
    if squeeze(block(code, INSTALL_SETTINGS)) != SETTINGS_OBSERVER:
        raise ValueError("the settings observer is not the main-queue observer that republishes only on a change")
    installs = calls(code, "installSettingsObserver")
    if len(installs) != 1 or enclosing(code, installs[0][0]) != "publishCurrent":
        raise ValueError("the settings observer is not installed by publishCurrent alone")
    if squeeze(block(code, CURRENT_SETTINGS)) != "ShelfSettings(gate: gateInput(profiles: ProfileStore.shared), " \
                                                 "style: requestedLayout)":
        raise ValueError("the settings compared are not the whole gate input and the requested layout")
    if squeeze(block(code, SHELF_SETTINGS)) != "let gate: TopShelfPlan.GateInput let style: TopShelfSnapshot.Layout":
        raise ValueError("the recorded settings are not the gate input and the layout")
    current = block(code, PUBLISH_CURRENT)
    places = [current.find(line) for line in (GATE_INPUT, RECORD_SETTINGS, GATE_FROM_INPUT)]
    if min(places) < 0 or places != sorted(places):
        raise ValueError("publishCurrent does not record the settings it gates on before it decides anything")
    if len(re.findall(r"(?<![A-Za-z0-9_.])lastSettings\s*=", code)) != 1:
        raise ValueError("the recorded settings are written outside publishCurrent")


def pin_opt_in_contract(writer: str) -> None:
    """A PIN profile's choice is stored as the marker of its current PIN, or removed, and read back the same way.

    A plain flag would outlive the PIN it was given under. The salt is made in one place, once. A marker that no
    longer counts is removed as soon as the settings change and on every publication, so a PIN removed or changed
    and then set again with the same digits does not bring the choice back.
    """
    code = scan(writer, keep_literals=False)
    if "TopShelfPlan.pinOptInIsOn(" not in block(code, PIN_VISIBLE):
        raise ValueError("a PIN profile's choice is not read as the marker of its current PIN")
    setter = block(code, SET_PIN_VISIBLE)
    if "TopShelfPlan.pinOptInMarker(" not in setter or "defaults.removeObject(forKey: key)" not in setter:
        raise ValueError("a PIN profile's choice is not stored as the marker of its PIN, or not removed")
    if re.search(r"\.\s*set\s*\(\s*(?:true|false)\b", setter):
        raise ValueError("a PIN profile's choice is stored as a plain flag")
    for index, _ in calls(code, "pinOptInSalt"):
        if enclosing(code, index) != "setPinnedProfileVisible":
            raise ValueError("the salt is asked for outside the store of a choice")
    writes = [match.start() for match in re.finditer(r"forKey:\s*pinOptInSaltKey", code)]
    if sorted(enclosing(code, index) for index in writes) != ["forgetStalePinOptIns", "gateInput",
                                                               "isPinnedProfileVisible", "pinOptInSalt", "pinOptInSalt"]:
        raise ValueError("the salt is read or written outside the opt-in and the gate")
    sweep = squeeze(block(code, FORGET_STALE))
    for needed in ("for profile in ProfileStore.shared.profiles", "TopShelfPlan.pinOptInIsStale(",
                   "defaults.removeObject(forKey: key)"):
        if needed not in sweep:
            raise ValueError(f"a choice that no longer counts is not removed: no {needed!r}")
    places = sorted(enclosing(code, index) for index, _ in calls(code, "forgetStalePinOptIns"))
    if places != ["installSettingsObserver", "publishCurrent"] or not main_actor_function(code, "forgetStalePinOptIns"):
        raise ValueError("a choice that no longer counts is not removed when the settings change and on every publication")


@check("each shelf key is typed once, in the writer, and named by every other tvOS file; no other platform names one")
def _() -> None:
    shelf_keys_contract(read(WRITER), read(SETTINGS), app_sources())


@check("a tvOS file that types a shelf key, or an iPhone, iPad or Mac file that names one, is refused")
def _() -> None:
    writer, settings, sources = read(WRITER), read(SETTINGS), app_sources()
    retyped = changed(settings, "@AppStorage(TopShelfSnapshotWriter.styleKey)", '@AppStorage("vortx.topShelf.style")')
    rejects(shelf_keys_contract, writer, retyped, {**sources, "app/SourcesTV/SettingsView.swift": retyped})
    mirrored = 'let shelfStyle = "vortx.topShelf.style"\n'
    rejects(shelf_keys_contract, writer, settings, {**sources, "app/SourcesiOS/iOSSettingsView.swift": mirrored})
    shared = 'let salt = "vortx.topShelf.pinOptInSalt"\n'
    rejects(shelf_keys_contract, writer, settings, {**sources, "app/SourcesShared/ProfilesView.swift": shared})
    twice = writer + '\nlet again = "vortx.topShelf.showRecommended"\n'
    rejects(shelf_keys_contract, twice, settings, sources)


@check("the salt and every profile's opt-in stay on the device, and the show and style settings sync")
def _() -> None:
    backup_contract(read(WRITER), read(BACKUP))


@check("a sync list that lets the salt or an opt-in travel, or keeps a synced setting local, is refused")
def _() -> None:
    writer, backup = read(WRITER), read(BACKUP)
    rejects(backup_contract, writer, changed(backup, '        "vortx.topShelf.pinOptInSalt",\n', ""))
    rejects(backup_contract, writer, changed(backup, '        "vortx.topShelf.pinnedProfileVisible.",\n', ""))
    rejects(backup_contract, writer, changed(backup, '        "vortx.topShelf.pinOptInSalt",\n',
                                             '        "vortx.topShelf.pinOptInSalt",\n        "vortx.topShelf.style",\n'))
    rejects(backup_contract, writer, changed(backup, '        "vortx.topShelf.pinnedProfileVisible.",\n',
                                             '        "vortx.topShelf.pinnedProfileVisible.",\n        "vortx.topShelf.",\n'))


@check("the shelf rows and captions are verbatim, publish from their setters, and VortX Lite shows one line instead")
def _() -> None:
    settings_rows_contract(read(SETTINGS), read(STRINGS))


@check("a caption reworded, a variant word, a long dash or a row without its publication is refused")
def _() -> None:
    settings, catalog = read(SETTINGS), read(STRINGS)
    rejects(settings_rows_contract, changed(settings, "Kids profiles never show these.", "Kids profiles never see these."),
            catalog)
    rejects(settings_rows_contract, changed(settings, '            Text("' + STYLE_CAPTION + '")\n',
                                            '            Text("' + STYLE_CAPTION + '")\n'
                                            '            Text("The Pro shelf comes with VortX Plus.")\n'), catalog)
    rejects(settings_rows_contract, changed(settings, "VortX uses Rows by itself", "VortX uses Rows by itself \u2014"),
            catalog)
    for label in (RECOMMENDED_LABEL, STYLE_LABEL, PIN_LABEL):
        get, put = binding_closures(scan(settings, keep_literals=True), label)
        rejects(settings_rows_contract, changed(settings, put, put.replace(PUBLISH, "_ = ()")), catalog)
    rejects(settings_rows_contract, settings, catalog.replace('"' + PIN_CAPTION + '"', '"A PIN caption"', 1))


@check("a recommended row that ignores the default, a PIN row that captures its profile, or a chained observer is refused")
def _() -> None:
    settings, catalog = read(SETTINGS), read(STRINGS)
    rejects(settings_rows_contract, changed(settings, "showContinueWatchingStored: topShelfCWStored)",
                                            "showContinueWatchingStored: nil)"), catalog)
    rejects(settings_rows_contract, changed(settings, "TopShelfPlan.effectiveShowRecommended(stored: topShelfRecommended,",
                                            "(topShelfRecommended ?? true) || TopShelfPlan.effectiveShowRecommended("
                                            "stored: topShelfRecommended,"), catalog)
    rejects(settings_rows_contract, changed(settings, "TopShelfSnapshotWriter.isPinnedProfileVisible(profiles.activeID)",
                                            "TopShelfSnapshotWriter.isPinnedProfileVisible(pinProfile)"), catalog)
    rejects(settings_rows_contract, changed(settings, 'choice == "1", profileID: profiles.activeID)',
                                            'choice == "1", profileID: pinProfile)'), catalog)
    rejects(settings_rows_contract, changed(settings, "            " + PIN_BRANCH + "\n", "            if true {\n"), catalog)
    rejects(settings_rows_contract, changed(settings, 'searchControl { section("Appearance") { topShelfSettings } }',
                                              'EmptyView()'), catalog)
    rejects(settings_rows_contract, changed(settings, "if isSearching, settingsSearch?.admits(destination) == true",
                                              "if isSearching"), catalog)
    rejects(settings_rows_contract, changed(settings, "            topShelfSettings\n",
                                            "            topShelfSettings\n"
                                            "                .onChange(of: topShelfStyle) { TopShelfSnapshotWriter.publishCurrent() }\n"),
            catalog)


@check("an app without the extension that shows controls, or no VortX Lite line, is refused")
def _() -> None:
    settings, catalog = read(SETTINGS), read(STRINGS)
    rejects(settings_rows_contract, changed(settings, SHIPS_TOP_SHELF, SHIPS_TOP_SHELF.replace(" != nil", " == nil || true")),
            catalog)
    lite = '            Text("' + LITE_LINE + '")\n'
    rejects(settings_rows_contract, changed(settings, lite, lite + "            choiceRow(String(localized: \"Lite\"), "
                                                                   "[(\"1\", \"Show\")], selection: .constant(\"1\"))\n"),
            catalog)
    rejects(settings_rows_contract, changed(settings, lite, '            Text("Coming soon.")\n'), catalog)


@check("a settings change while the app runs republishes, compared over the whole gate input and the style")
def _() -> None:
    settings_observer_contract(read(WRITER))


@check("an observer that republishes on every write, off the delivery turn, or against a partial record is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(settings_observer_contract, changed(writer, "used != currentSettings() || ", ""))
    rejects(settings_observer_contract, changed(writer, " || lastComposition?.catalogAccess?.isCurrent == false", ""))
    rejects(settings_observer_contract, changed(writer, "                DispatchQueue.main.async(execute: check)\n",
                                                "                check()\n"))
    rejects(settings_observer_contract, changed(writer, "                guard !settingsCheckPending else { return }\n", ""))
    rejects(settings_observer_contract, changed(writer, "UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in\n",
                                                "UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in\n"))
    in_turn = ("                    MainActor.assumeIsolated { () -> Void in\n"
               "                        settingsCheckPending = false\n")
    rejects(settings_observer_contract, changed(writer, in_turn, in_turn.replace(
        "MainActor.assumeIsolated { () -> Void in", "Task { @MainActor () -> Void in")))
    rejects(settings_observer_contract, changed(writer, "        " + GATE_FROM_INPUT + "\n",
                                                "        let gate = TopShelfPlan.gate(gateInput(profiles: profiles))\n"))
    rejects(settings_observer_contract, changed(writer, "style: requestedLayout)\n    }\n",
                                                "style: .spotlight)\n    }\n"))
    rejects(settings_observer_contract, changed(writer, "        installSettingsObserver()\n", ""))


@check("a PIN profile's choice is the marker of its current PIN, never a plain flag")
def _() -> None:
    pin_opt_in_contract(read(WRITER))


@check("a PIN choice stored as a flag, or a salt made outside the store of a choice, is refused")
def _() -> None:
    writer = read(WRITER)
    marker = "defaults.set(TopShelfPlan.pinOptInMarker(profileID: profileID.uuidString, pin: pin, salt: pinOptInSalt()),"
    rejects(pin_opt_in_contract, changed(writer, marker, "defaults.set(true,"))
    rejects(pin_opt_in_contract, changed(writer, "        let salt = defaults.string(forKey: pinOptInSaltKey)\n",
                                         "        let salt = pinOptInSalt()\n"))
    rejects(pin_opt_in_contract, changed(writer, "salt: currentSalt) else { continue }\n            defaults.removeObject(forKey: key)\n",
                                         "salt: currentSalt) else { continue }\n"))
    rejects(pin_opt_in_contract, changed(writer, "        forgetStalePinOptIns()\n        storeDerivedHide()\n",
                                         "        storeDerivedHide()\n"))


# Links from the shelf on Apple TV

DETAIL = ROOT / "app/SourcesTV/DetailView.swift"
SYNC_SHELL_COVER = "private func syncShellCover()"
HOLD_LINK = "private func holdLink(_ target: DeepLinkDetailTarget)"
DROP_LINK = "private func dropLink(_ target: DeepLinkDetailTarget)"
KIDS_CONTINUE_WATCHING = "private func kidsContinueWatching(_ target: DeepLinkDetailTarget)"
SHELF_TRAILER_CLAIM = "private func shelfTrailerClaim(for target: DeepLinkDetailTarget,"
CLAIM_TRAILER = "func claimTrailer(for target: DeepLinkDetailTarget) -> Bool"
HANDLE = "func handle(_ url: URL, applyInfuseImmediately: Bool)"
LINK_TARGET = "struct DeepLinkDetailTarget: Identifiable, Hashable"
LINK_TARGET_FIELDS = ("let id: String let type: String let action: TopShelfPlan.LinkAction let parkedAt: Date "
                      "var episode: VortXLink.Episode? = nil var startSeconds: Int? = nil "
                      "var intent: VortXLink.Intent = .open")
ADMISSION_SOURCE = "app/SourcesShared/VortXLinkAdmission.swift"
ADMISSION_DECIDE = "static func decide("
ADMISSION_DECISION_ARGUMENTS = ("requested: .open, isKids: isKids, selectionLoaded: kids.loaded, "
                                "isInContinueWatching: kids.contains, isPublishedRecommendation: false, "
                                "trailersEnabled: false")
CLAIM_BODY = ("guard target.action == .trailer, detailTarget == target, claimedTrailer != target else { return false } "
              "claimedTrailer = target return true")
LINK_DECISION_ARGUMENTS = ('requested: target.action, isKids: isKids, selectionLoaded: kids.loaded, '
                           'isInContinueWatching: kids.contains, isPublishedRecommendation: '
                           'TopShelfSnapshotWriter.isPublishedRecommendation(type: target.type, id: target.id), '
                           'trailersEnabled: RemoteConfig.snapshot.isFeatureOn("trailers", default: true)')
LINK_DECISION_INPUTS = ("let isKids = profiles.active?.isKids == true "
                        "let kids = isKids ? kidsContinueWatching(target) : (loaded: false, contains: false)")
LINK_DECISION_ARMS = ("case .present(let action): linkHold = nil next = .deepLink(target, action) "
                      "case .hold: holdLink(target) return case .drop: dropLink(target) return")
PRESENTED_LINK = ("case .deepLink(let target, _): guard shellVisible, router.detailTarget == target else { "
                  "beginHostDismissal(); return }")
HOLD_BODY = ("guard let hold = linkHold, hold.target == target else { linkHold = LinkHold(target: target, since: Date()) "
             "lookAgainWhileHeld(target) return } "
             "guard Date().timeIntervalSince(hold.since) > Self.linkHoldLimit else { return } dropLink(target)")
LOOK_AGAIN = "private func lookAgainWhileHeld(_ target: DeepLinkDetailTarget)"
LOOK_AGAIN_BODY = ("let delays: [TimeInterval] = Array(stride(from: Self.linkHoldPoll, to: Self.linkHoldLimit, "
                   "by: Self.linkHoldPoll)) + [Self.linkHoldLimit + 0.5] for delay in delays { "
                   "DispatchQueue.main.asyncAfter(deadline: .now() + delay) { guard linkHold?.target == target else "
                   "{ return } syncShellCover() } }")
HOLD_POLL = "private static let linkHoldPoll: TimeInterval = 1"
DROP_BODY = ('linkHold = nil DiagnosticsLog.log("deeplink", "dropped for a Kids profile") '
             "guard router.detailTarget == target else { return } router.detailTarget = nil")
HOLD_LIMIT = "private static let linkHoldLimit: TimeInterval = 10"
CW_OBSERVER = (".onReceive(core.$continueWatching) { _ in guard linkHold != nil else { return } "
               "DispatchQueue.main.async { syncShellCover() } }")
KIDS_BODY = ("let snapshot = TopShelfSnapshotWriter.publicationSnapshot(core: core, profiles: profiles) "
             "guard snapshot.intent.isCurrent(core: core, profiles: profiles), !snapshot.selection.items.isEmpty else { "
             "return (loaded: false, contains: false) } "
             "let contains = snapshot.selection.items.contains { (item: CoreCWItem) -> Bool in "
             "item.type == target.type && item.id == target.id } return (loaded: true, contains: contains)")
LINK_COVER_ARM = "case .deepLink(let target, let action):"
LINK_COVER = ("NavigationStack { DetailView(type: target.type, id: target.id, "
              "initialResumeSeconds: target.startSeconds.map(Double.init), initialResumeFromLink: true, linkEpisode: target.episode, "
              "shelfTrailerClaim: shelfTrailerClaim(for: target, presenting: action)) }")
QUEUE_COVER_ARM = "case .queueDetail(let route):"
CLAIM_HELPER_BODY = ("guard action == .trailer else { return nil } let claim: @MainActor () -> Bool = { () -> Bool in "
                     "DeepLinkRouter.shared.claimTrailer(for: target) } return claim")
COVER_ID = "case deepLink(type: String, id: String, action: TopShelfPlan.LinkAction)"
COVER_ID_MAP = "case .deepLink(let target, let action): return .deepLink(type: target.type, id: target.id, action: action)"
SHELF_CLAIM_PROPERTY = "var shelfTrailerClaim: (@MainActor () -> Bool)? = nil"
SHELF_TASK_ID = "private var shelfTrailerTaskID: String?"
SHELF_TASK_ID_BODY = "guard shelfTrailerClaim != nil else { return nil } return fencedMeta?.id"
SHELF_PLAY = "private func playShelfTrailerIfClaimed() async"
SHELF_PLAY_BODY = ("guard let claim = shelfTrailerClaim, let m = fencedMeta, hasFullTrailer(m), claim() else { return } "
                   "await playFullTrailerInApp(m)")
SHELF_TASK = ".task(id: shelfTrailerTaskID) { await playShelfTrailerIfClaimed() }"
TRAILER_RESOLVERS = ("YouTubeDirectResolver", "resolveFullTrailerURL", "preferredTrailerYouTubeID", "directTrailerURL",
                     "DirectTrailerSource",
                     "PlaybackRequest", "StremioServer", "presenter", "openTrailerInYouTubeApp")
LEDGER_READ = ("let ledger = UserDefaults.standard.stringArray(forKey: trailerLedgerKey) ?? [] "
               "return ledger.prefix(TopShelfSnapshot.maxSpotlightPool).contains(trailerLedgerEntry(type: type, id: id))")
LEDGER_RECORD = "private static func recordTrailerLedger(_ recommended: [TopShelfSnapshot.Item],"
LEDGER_RECORD_BODY = ("guard recommended.isEmpty || result == .written || result == .unchanged else { return } "
                      "var ledger: [String] = [] "
                      "for item in recommended where ledger.count < TopShelfSnapshot.maxSpotlightPool { "
                      "let entry = trailerLedgerEntry(type: item.type, id: item.id) "
                      "if !ledger.contains(entry) { ledger.append(entry) } } "
                      "let defaults = UserDefaults.standard "
                      "guard (defaults.stringArray(forKey: trailerLedgerKey) ?? []) != ledger else { return } "
                      "if ledger.isEmpty { defaults.removeObject(forKey: trailerLedgerKey) } "
                      "else { defaults.set(ledger, forKey: trailerLedgerKey) }")
LEDGER_AFTER_WRITE = ("let outcome = TopShelfSnapshot.writeOutcome(content) let result = outcome.result "
                      "recordTrailerLedger(outcome.content?.recommended ?? content.recommended, after: result)")
PUBLISH_FUNCTION = "private static func publish(_ content: TopShelfSnapshot.Content, reason: String)"
IS_PUBLISHED = "static func isPublishedRecommendation(type: String, id: String) -> Bool"


def app_calls(sources: Dict[str, str], name: str) -> List[Tuple[str, str]]:
    """Each call of `name` in the app sources, as the file and the function it stands in.

    Only a file that holds the name at all is scanned, so a file the scanner cannot read fails this only when it
    could hold such a call.
    """
    found: List[Tuple[str, str]] = []
    for path, text in sources.items():
        if name not in text:
            continue
        code = scan(text, keep_literals=False)
        found += [(path, enclosing(code, index)) for index, _ in calls(code, name)]
    return found


def link_decision_contract(root: str, router: str, sources: Dict[str, str]) -> None:
    """A parked link is decided where its title page would be presented, and nowhere else.

    The scheme is an open door and a link can arrive before the profile is settled, so the router only parks it with
    the action it asked for. `syncShellCover` decides once the profile picker and a PIN have run: a trailer only for
    a title this app itself published as recommended while trailers are on, nothing for a Kids profile outside its
    own Continue Watching, and a wait while that profile's selection loads. A held link is looked at again when
    Continue Watching changes and every second while it waits, so a selection from Trakt or SIMKL, which the
    engine's publisher does not announce, presents it within a second; it is dropped once it has waited longer
    than ten seconds.

    On iPhone, iPad and Mac a shared link has no trailer: `VortXLinkAdmission.decide` asks the same rule for an
    open link only, never as a published recommendation and never with trailers on, so the Kids rule is the one
    Apple TV applies. Nothing else in the apps takes the decision.
    """
    expected = [(ADMISSION_SOURCE, "decide"), ("app/SourcesTV/RootTabView.swift", "syncShellCover")]
    if app_calls(sources, "linkDecision") != expected:
        raise ValueError("the link decision is not taken in syncShellCover and the shared link admission alone")
    admission = scan(sources[ADMISSION_SOURCE], keep_literals=False)
    asked = calls(block(admission, ADMISSION_DECIDE), "TopShelfPlan.linkDecision")
    if len(asked) != 1 or squeeze(asked[0][1]) != ADMISSION_DECISION_ARGUMENTS:
        raise ValueError("the shared link admission asks for more than an open link under the Kids rule")
    text, code = scan(root, keep_literals=True), scan(root, keep_literals=False)
    sync = block(text, SYNC_SHELL_COVER)
    decisions = calls(sync, "TopShelfPlan.linkDecision")
    if len(decisions) != 1 or squeeze(decisions[0][1]) != LINK_DECISION_ARGUMENTS:
        raise ValueError("syncShellCover does not decide from the link's action, the profile and the published list")
    squeezed = squeeze(sync)
    for part in (LINK_DECISION_INPUTS, LINK_DECISION_ARMS, PRESENTED_LINK):
        if part not in squeezed:
            raise ValueError(f"syncShellCover does not hold {part[:60]!r}")
    if len(re.findall(r"\.deepLink\(\s*target\s*,", sync)) != 1:
        raise ValueError("a link is presented other than as decided")
    if squeeze(block(code, HOLD_LINK)) != HOLD_BODY or HOLD_LIMIT not in squeeze(code):
        raise ValueError("a held link is not dropped once it has waited longer than ten seconds")
    if squeeze(block(code, LOOK_AGAIN)) != LOOK_AGAIN_BODY or HOLD_POLL not in squeeze(code):
        raise ValueError("a held link is not looked at again every second while it waits")
    if squeeze(block(text, DROP_LINK)) != DROP_BODY:
        raise ValueError("a dropped link is not forgotten, or a newer parked link is cleared with it")
    if squeeze(block(code, KIDS_CONTINUE_WATCHING)) != KIDS_BODY:
        raise ValueError("a Kids profile is not checked against its own current Continue Watching")
    if squeeze(code).count(CW_OBSERVER) != 1:
        raise ValueError("a held link is not looked at again when Continue Watching changes")
    handle = scan(block(scan(router, keep_literals=False), HANDLE), keep_literals=False)
    for name in ("linkDecision", "isPublishedRecommendation", "isKids", "claimTrailer", "linkHold"):
        if mentions(handle, name):
            raise ValueError(f"the router decides a link when it arrives: it names {name}")


def link_claim_contract(root: str, router: str, detail: str, sources: Dict[str, str]) -> None:
    """Only a link presented as a trailer can run one, once, through the title page's own trailer action.

    The cover hands the title page a claim only when the decision was a trailer. The router answers true once per
    parked link, so the page shown again after the trailer, or after a profile change, does not replay it. The page
    runs the trailer through `playFullTrailerInApp`, the action of its own Trailer button, after the loaded meta shows
    a trailer exists and the claim answers, and resolves nothing itself. No link path asks a page to start playback.
    """
    router_code = scan(router, keep_literals=False)
    if squeeze(block(router_code, CLAIM_TRAILER)) != CLAIM_BODY:
        raise ValueError("the router's claim is not true once per parked trailer link")
    if len(re.findall(r"(?<![A-Za-z0-9_.])claimedTrailer\s*=", router_code)) != 1:
        raise ValueError("the claimed link is changed outside the claim")
    if squeeze(block(router_code, LINK_TARGET)) != LINK_TARGET_FIELDS:
        raise ValueError("a parked link does not carry its action and when it was parked")
    if app_calls(sources, "claimTrailer") != [("app/SourcesTV/RootTabView.swift", "shelfTrailerClaim")]:
        raise ValueError("the trailer claim is asked for outside the cover's claim")
    root_code = scan(root, keep_literals=False)
    if squeeze(block(root_code, SHELF_TRAILER_CLAIM)) != CLAIM_HELPER_BODY:
        raise ValueError("a link not presented as a trailer hands the title page a claim")
    if COVER_ID not in squeeze(root_code) or COVER_ID_MAP not in squeeze(root_code):
        raise ValueError("the cover's identity does not include the presented action")
    arms = [match.start() for match in re.finditer(re.escape(LINK_COVER_ARM) + r"\s*NavigationStack", root_code)]
    if len(arms) != 1:
        raise ValueError("expected exactly one cover arm for a link")
    start = arms[0]
    arm = root_code[start:root_code.index(QUEUE_COVER_ARM, start)]
    if squeeze(arm[len(LINK_COVER_ARM):]) != LINK_COVER:
        raise ValueError("a link's cover is not the title page with the claim of its decision")
    detail_code = scan(detail, keep_literals=False)
    for name, part in (("the link", arm), ("the router", router_code)):
        if mentions(part, "autoPlayOnAppear"):
            raise ValueError(f"{name} asks a title page to start playback")
    if SHELF_CLAIM_PROPERTY not in squeeze(detail_code):
        raise ValueError("the title page has no optional main-actor claim")
    if squeeze(block(detail_code, SHELF_TASK_ID)) != SHELF_TASK_ID_BODY:
        raise ValueError("the shelf trailer task is not keyed on the loaded meta, or runs without a claim")
    if not main_actor_function(detail_code, "playShelfTrailerIfClaimed"):
        raise ValueError("the shelf trailer does not run on the main actor")
    play = block(detail_code, SHELF_PLAY)
    if squeeze(play) != SHELF_PLAY_BODY:
        raise ValueError("the shelf trailer does not wait for a trailer to exist and for the claim before it plays")
    for name in TRAILER_RESOLVERS + ("autoPlayOnAppear",):
        if mentions(play, name):
            raise ValueError(f"the shelf trailer reaches {name} instead of the page's own trailer action")
    if squeeze(detail_code).count(SHELF_TASK) != 1 or len(calls(detail_code, "playShelfTrailerIfClaimed")) != 1:
        raise ValueError("the shelf trailer is not one task keyed on the loaded meta")
    if len(re.findall(r"(?<![A-Za-z0-9_])shelfTrailerClaim(?![A-Za-z0-9_])", detail_code)) != 3:
        raise ValueError("the title page uses its claim outside the shelf trailer task")


def trailer_ledger_contract(writer: str) -> None:
    """A trailer link is checked against what this app itself last published as recommended.

    The list is recorded right after each write, from the recommended part the write reports the file now holds,
    which an overflow can leave empty, or, when the write failed, from the part asked for only when that is empty,
    which can only narrow the list. It keeps at most eight entries and is written
    only when it changed, so an unchanged publication writes nothing to the settings.
    """
    code = scan(writer, keep_literals=False)
    if squeeze(block(code, IS_PUBLISHED)) != LEDGER_READ:
        raise ValueError("a link is not checked against at most eight entries of the published list")
    if squeeze(block(code, LEDGER_RECORD)) != LEDGER_RECORD_BODY:
        raise ValueError("the published list is not recorded from the write, capped, and written only on a change")
    records = calls(code, "recordTrailerLedger")
    if len(records) != 1 or enclosing(code, records[0][0]) != "publish":
        raise ValueError("the published list is recorded outside the one write")
    if LEDGER_AFTER_WRITE not in squeeze(block(code, PUBLISH_FUNCTION)):
        raise ValueError("the published list is not recorded from the result of the write it follows")
    places = [enclosing(code, match.start()) for match in re.finditer(r"forKey:\s*trailerLedgerKey", code)]
    if places != ["isPublishedRecommendation", "recordTrailerLedger", "recordTrailerLedger", "recordTrailerLedger"]:
        raise ValueError("the published list is read or written outside its reader and its record")


@check("a parked link is decided in syncShellCover, from the profile, the published list and the trailer switch")
def _() -> None:
    link_decision_contract(read(ROOT_TAB), read(ROUTER), app_sources())


@check("a link decided on arrival, presented against the decision, or held without an end is refused")
def _() -> None:
    root, router, sources = read(ROOT_TAB), read(ROUTER), app_sources()
    rejects(link_decision_contract, root, router, {**sources, "app/SourcesTV/DeepLinkRouter.swift": changed(
        router, "            detailTarget = DeepLinkDetailTarget(id: id, type: type, action: .trailer, parkedAt: Date())\n",
        "            _ = TopShelfPlan.linkDecision(requested: .trailer, isKids: false, selectionLoaded: true,"
        " isInContinueWatching: false, isPublishedRecommendation: true, trailersEnabled: true)\n"
        "            detailTarget = DeepLinkDetailTarget(id: id, type: type, action: .trailer, parkedAt: Date())\n")})
    rejects(link_decision_contract, changed(root, "                next = .deepLink(target, action)\n",
                                            "                next = .deepLink(target, target.action)\n"), router, sources)
    rejects(link_decision_contract, changed(root, "                isPublishedRecommendation: TopShelfSnapshotWriter."
                                                  "isPublishedRecommendation(type: target.type, id: target.id),\n",
                                            "                isPublishedRecommendation: true,\n"), router, sources)
    rejects(link_decision_contract, changed(root, 'trailersEnabled: RemoteConfig.snapshot.isFeatureOn("trailers", default: true)',
                                            "trailersEnabled: true"), router, sources)
    rejects(link_decision_contract, changed(root, "            case .hold:\n                holdLink(target)\n",
                                            "            case .hold:\n                linkHold = nil\n"), router, sources)
    rejects(link_decision_contract, changed(root, HOLD_LIMIT + "\n",
                                            HOLD_LIMIT.replace("= 10", "= 60") + "\n"), router, sources)
    rejects(link_decision_contract, changed(root, HOLD_POLL + "\n", HOLD_POLL.replace("= 1", "= 5") + "\n"),
            router, sources)
    rejects(link_decision_contract, changed(root, " + [Self.linkHoldLimit + 0.5]", ""), router, sources)
    rejects(link_decision_contract, changed(root, "!snapshot.selection.items.isEmpty", "true"), router, sources)
    rejects(link_decision_contract, changed(root, "            guard linkHold != nil else { return }\n", ""), router, sources)
    rejects(link_decision_contract, changed(root, "        guard router.detailTarget == target else { return }\n"
                                                  "        router.detailTarget = nil\n",
                                            "        router.detailTarget = nil\n"), router, sources)
    admission = sources[ADMISSION_SOURCE]
    for old, new in (("requested: .open,", "requested: .trailer,"),
                     ("isPublishedRecommendation: false,", "isPublishedRecommendation: true,"),
                     ("trailersEnabled: false)", "trailersEnabled: true)"),
                     ("isInContinueWatching: kids.contains,", "isInContinueWatching: true,")):
        rejects(link_decision_contract, root, router, {**sources, ADMISSION_SOURCE: changed(admission, old, new)})
    rejects(link_decision_contract, root, router, {**sources, "app/SourcesiOS/iOSDeepLinkHost.swift": sources[
        "app/SourcesiOS/iOSDeepLinkHost.swift"] + "\nfunc admitted() -> TopShelfPlan.LinkDecision { "
        "TopShelfPlan.linkDecision(requested: .open, isKids: false, selectionLoaded: true, isInContinueWatching: "
        "false, isPublishedRecommendation: false, trailersEnabled: false) }\n"})


@check("only a link presented as a trailer runs one, once, through the title page's own trailer action")
def _() -> None:
    link_claim_contract(read(ROOT_TAB), read(ROUTER), read(DETAIL), app_sources())


@check("a claim given to every link, a replayed claim, a resolver call or an autoplaying link is refused")
def _() -> None:
    root, router, detail, sources = read(ROOT_TAB), read(ROUTER), read(DETAIL), app_sources()
    rejects(link_claim_contract, changed(root, "        guard action == .trailer else { return nil }\n", ""),
            router, detail, sources)
    rejects(link_claim_contract, root, changed(router, ", claimedTrailer != target else { return false }",
                                               " else { return false }"), detail, sources)
    rejects(link_claim_contract, changed(root, "shelfTrailerClaim: shelfTrailerClaim(for: target, presenting: action))",
                                         "shelfTrailerClaim: shelfTrailerClaim(for: target, presenting: action),\n"
                                         "                                       autoPlayOnAppear: true)"),
            router, detail, sources)
    rejects(link_claim_contract, root, router, changed(detail, "hasFullTrailer(m), claim() else { return }",
                                                       "claim() else { return }"), sources)
    rejects(link_claim_contract, root, router, changed(detail, "        await playFullTrailerInApp(m)\n    }\n\n    /// #95",
                                                       "        _ = await resolveFullTrailerURL(m)\n    }\n\n    /// #95"),
            sources)
    rejects(link_claim_contract, root, router, changed(detail, "        return fencedMeta?.id\n", "        return id\n"),
            sources)
    for old in ("initialResumeSeconds: target.startSeconds.map(Double.init),\n", "initialResumeFromLink: true,\n", "linkEpisode: target.episode,\n"):
        rejects(link_claim_contract, changed(root, old, ""), router, detail, sources)
    rejects(link_claim_contract, root, changed(router, "    var startSeconds: Int? = nil\n", ""), detail, sources)
    rejects(link_claim_contract, root, router, detail, {**sources, "app/SourcesTV/HomeView.swift": read(HOME)
                                                        + "\nfunc replay(_ t: DeepLinkDetailTarget) -> Bool "
                                                          "{ DeepLinkRouter.shared.claimTrailer(for: t) }\n"})


@check("a trailer link is checked against at most eight titles this app last published as recommended")
def _() -> None:
    trailer_ledger_contract(read(WRITER))


@check("a published list recorded on a failed write, uncapped, rewritten unchanged or read past eight is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(trailer_ledger_contract, changed(writer, "        guard recommended.isEmpty || result == .written || "
                                                     "result == .unchanged else { return }\n", ""))
    rejects(trailer_ledger_contract, changed(writer, " where ledger.count < TopShelfSnapshot.maxSpotlightPool", ""))
    rejects(trailer_ledger_contract, changed(writer, "        guard (defaults.stringArray(forKey: trailerLedgerKey) ?? [])"
                                                     " != ledger else { return }\n", ""))
    rejects(trailer_ledger_contract, changed(writer, "return ledger.prefix(TopShelfSnapshot.maxSpotlightPool).contains(",
                                             "return ledger.contains("))
    record = "        recordTrailerLedger(outcome.content?.recommended ?? content.recommended, after: result)\n"
    rejects(trailer_ledger_contract, changed(writer, record, ""))
    rejects(trailer_ledger_contract, changed(writer, record, "        recordTrailerLedger(content.recommended, after: result)\n"))


@check("no deeplink log line in the shell uses a title id")
def _() -> None:
    log_contract(read(ROOT_TAB))


# Signing out clears the shelf, and the remote spotlight switch reaches the writer

SYNC_MANAGER = ROOT / "app/SourcesShared/VortXSyncManager.swift"
STREMIO_ACCOUNT = ROOT / "app/SourcesShared/StremioAccount.swift"
REMOTE_CONFIG = ROOT / "app/SourcesShared/RemoteConfig.swift"
SYNC_MANAGER_SOURCE = "app/SourcesShared/VortXSyncManager.swift"
STREMIO_ACCOUNT_SOURCE = "app/SourcesShared/StremioAccount.swift"
WRITER_TYPE = "TopShelfSnapshotWriter"
CLEAR = "static func clear()"
CLEAR_CALL = "TopShelfSnapshotWriter.clear"
SIGN_OUT_PATHS = [(STREMIO_ACCOUNT_SOURCE, "signOut"), (SYNC_MANAGER_SOURCE, "completeSignOut")]
SIGN_OUT = "func signOut() {"
COMPLETE_SIGN_OUT = "private func completeSignOut(fence: AuthOperationCapture) -> Bool"
SIGNED_OUT_STATE = "publishSignedOutState:"
SIGNED_OUT_FLAG = "self.isSignedIn = false"
TVOS_ONLY = "#if os(tvOS)"
DIRECTIVE = re.compile(r"^[ \t]*#(if|elseif|else|endif)(?![A-Za-z0-9_])[^\n]*", flags=re.M)
BARE_CLEAR = re.compile(r"(?<![A-Za-z0-9_.])clear\s*\(")
FORGOTTEN = ("forYouOffer = .pending", "forYouOfferProfileID = nil", "retainedRecommendations = nil",
             "retainedRecommendationsLoaded = true")
KEY_LOOP = re.compile(r"let defaults = UserDefaults\.standard for key in defaults\.dictionaryRepresentation\(\)\.keys "
                      r"where (.+?) \{ defaults\.removeObject\(forKey: key\) \}")
REMOVED_KEYS = {"key.hasPrefix(pinnedProfileVisibleKeyPrefix)", "key == pinOptInSaltKey"}
WIPES = "static func wipesWideFolder("
EMPTY_CONTENT = "TopShelfSnapshot.Content(items: [], recommended: [], layout: .rows, labels: nil)"
FEATURES = "struct Features: Decodable"
FEATURES_MAP = "if let f = data.features"
SPOTLIGHT_KEY = "topShelfSpotlight"
FEATURE_READ = re.compile(r'isFeatureOn\(\s*"([^"]*)"\s*,\s*default:\s*([A-Za-z]+)\s*\)')
FEATURE_PUT = re.compile(r'put\(\s*"([^"]*)"\s*,\s*f\.([A-Za-z_][A-Za-z0-9_]*)\s*\)')
REMOTE_SWITCH = "private static var remoteSpotlightOn: Bool"
INSTALL_AND_ANNOUNCE = "private func installAndAnnounce(_ resolved: ResolvedConfig) async"
DID_INSTALL = 'static let didInstall = Notification.Name("vortx.remoteConfig.didInstall")'
DID_INSTALL_POST = "NotificationCenter.default.post(name: Self.didInstall, object: nil)"
SOURCE_INDEX_POST = "name: Self.sourceIndexFeatureDidInstall,"
INSTALL_REMOTE = "private static func installRemoteConfigObserver()"
REMOTE_OBSERVER = ("guard !remoteConfigObserverInstalled else { return } remoteConfigObserverInstalled = true "
                   "NotificationCenter.default.addObserver(forName: RemoteConfig.didInstall, object: nil, "
                   "queue: .main) { _ in MainActor.assumeIsolated { () -> Void in guard let used = "
                   "lastRemoteSpotlightOn, used != remoteSpotlightOn else { return } publishCurrent() } }")
REMOTE_RECORD = re.compile(r"(?<![A-Za-z0-9_.])lastRemoteSpotlightOn\s*=(?!=)")
REMOTE_USED = "let remoteOn = remoteSpotlightOn"
REMOTE_KEPT = "lastRemoteSpotlightOn = remoteOn"
SYNC_CLEAR = ("                #if os(tvOS)\n"
              "                // The Home screen shelf is visible without opening VortX. It is cleared here, where the\n"
              "                // signed-out state is published, and not at signOut()'s entry, which can return before a\n"
              "                // retry completes the sign-out.\n"
              "                TopShelfSnapshotWriter.clear()\n"
              "                #endif\n")
ACCOUNT_CLEAR = ("        #if os(tvOS)\n"
                 "        // The Home screen shelf is visible without opening VortX: nothing kept for this account stays.\n"
                 "        TopShelfSnapshotWriter.clear()\n"
                 "        #endif\n")


def tvos_only(code: str, index: int) -> bool:
    """Whether `index` stands directly inside a `#if os(tvOS)` branch, so the iPhone, iPad and Mac apps never build it."""
    directives = list(DIRECTIVE.finditer(code))
    before = [match for match in directives if match.start() < index]
    after = [match for match in directives if match.start() > index]
    return (bool(before) and squeeze(before[-1].group(0)) == TVOS_ONLY
            and bool(after) and after[0].group(1) == "endif")


def clear_contract(writer: str, plan: str, sources: Dict[str, str]) -> None:
    """`clear()` empties the shelf and forgets everything kept for it, and only a sign-out asks for that.

    Its empty publication, for its own reason, stops the wide-art pass and the playback prefetch, removes the wide
    folder on every group class and empties the list of published recommended titles. `clear()` then forgets the
    For You titles Home offered, the retained candidates in memory and on disk, every PIN profile's choice and the
    salt of those choices, so nothing kept for one account serves the next, even under a profile with the same id.
    It is called from the two places where a sign-out is published and from nowhere else: an auth boundary of one
    service publishes the empty shelf for its own reason and keeps what the viewer chose.
    """
    code = scan(writer, keep_literals=False)
    if not main_actor_function(code, "clear"):
        raise ValueError("clear is not on the main actor")
    body = block(code, CLEAR)
    squeezed = squeeze(body)
    if [squeeze(argument) for _, argument in calls(body, "publishEmpty")] != [".explicitClear"]:
        raise ValueError("clear does not publish the empty shelf once, for its own reason")
    for statement in FORGOTTEN:
        if statement not in squeezed:
            raise ValueError(f"clear does not do {statement!r}")
    if len(calls(body, "TopShelfRecommendationStore.clear")) != 1:
        raise ValueError("clear leaves the retained recommendations file")
    loop = KEY_LOOP.search(squeezed)
    if not loop or {part.strip() for part in loop.group(1).split("||")} != REMOVED_KEYS:
        raise ValueError("clear does not remove every PIN profile's choice and the salt of those choices")
    wide = block(code, CANCEL_WIDE)
    stop = wide.find("guard clear else { return }")
    if stop < 0 or "cancelWidePass()" not in wide[:stop] or "widePrefetchTask?.cancel()" not in wide[:stop] or \
            "running.cancel()" not in block(code, CANCEL_WIDE_PASS):
        raise ValueError("cancelWide does not stop the pass and the prefetch whatever it is asked to clear")
    plan_code = scan(plan, keep_literals=False)
    declared = re.search(r"enum EmptyReason: String, Sendable \{ case ([^}]*) \}", plan_code)
    if not declared:
        raise ValueError("the plan names no empty reasons")
    rule = block(plan_code, WIPES)
    named = {name.strip() for name in declared.group(1).split(",") if mentions(rule, name.strip())}
    if named != {"staleIntent"} or "reason != .staleIntent" not in squeeze(rule):
        raise ValueError("the wide folder is kept for a reason other than a selection that is not current")
    if EMPTY_CONTENT not in squeeze(block(code, PUBLISH_EMPTY)):
        raise ValueError("the empty publication carries recommended titles, so the published list would stay")
    empty_publication_contract(writer, plan)
    trailer_ledger_contract(writer)
    for match in BARE_CLEAR.finditer(code):
        if not re.search(r"func\s+$", code[:match.start()]):
            raise ValueError(f"{enclosing(code, match.start())} clears what the viewer chose without a sign-out")
    if sorted(app_calls(sources, CLEAR_CALL)) != sorted(SIGN_OUT_PATHS):
        raise ValueError("clear is called from somewhere other than the two sign-out paths")


def sign_out_contract(sync_manager: str, account: str) -> None:
    """Both sign-out paths clear the shelf, on Apple TV only, and VortX where its signed-out state is published.

    VortX publishes its signed-out state in the `publishSignedOutState` closure of `completeSignOut`, the one place
    a sign-out completes, at once or through a later retry. `signOut()` can return before that, so a clear at its
    entry could run before a Home re-seed republishes the signed-in titles, and then never again. Stremio sign-out
    always acts on the active profile's slot. The writer exists only in the Apple TV apps, so every mention of it in
    these shared files stands inside `#if os(tvOS)`.
    """
    sync, own = scan(sync_manager, keep_literals=False), scan(account, keep_literals=False)
    for name, code in ((SYNC_MANAGER_SOURCE, sync), (STREMIO_ACCOUNT_SOURCE, own)):
        for match in re.finditer(rf"(?<![A-Za-z0-9_]){WRITER_TYPE}(?![A-Za-z0-9_])", code):
            if not tvos_only(code, match.start()):
                raise ValueError(f"{name} names the writer outside a tvOS condition")
    complete = block(sync, COMPLETE_SIGN_OUT)
    if complete.count(SIGNED_OUT_STATE) != 1:
        raise ValueError("completeSignOut does not publish its signed-out state in one closure")
    opening = complete.index("{", complete.index(SIGNED_OUT_STATE))
    published = complete[opening + 1:closing(complete, opening)]
    cleared = calls(published, CLEAR_CALL)
    if len(cleared) != 1 or len(calls(sync, CLEAR_CALL)) != 1:
        raise ValueError("VortX sign-out does not clear the shelf exactly where its signed-out state is published")
    if not 0 <= published.find(SIGNED_OUT_FLAG) < cleared[0][0]:
        raise ValueError("VortX sign-out clears the shelf before its signed-out state is set")
    if mentions(block(sync, SIGN_OUT), WRITER_TYPE):
        raise ValueError("VortX signOut clears the shelf before the sign-out has completed")
    if len(calls(block(own, SIGN_OUT), CLEAR_CALL)) != 1 or len(calls(own, CLEAR_CALL)) != 1:
        raise ValueError("Stremio sign-out does not clear the shelf")


def remote_switch_contract(config: str, writer: str) -> None:
    """The remote spotlight switch reaches the writer: one key, declared, kept and read under the same name.

    The remote configuration keeps only the features its typed `Features` declares, through one `put` line each, so
    a key with no field is dropped at decode and a read of it always returns the baked default. The writer reads
    the switch once, with the default on, so a configuration that never arrives leaves the spotlight as shipped. A
    new configuration is announced on the main actor beside the existing announcement, where it is installed.
    """
    kept = scan(writer, keep_literals=True)
    reads = FEATURE_READ.findall(kept)
    if reads != [(SPOTLIGHT_KEY, "true")]:
        raise ValueError(f"the writer does not read the spotlight switch once, with the default on: {reads}")
    if squeeze(block(kept, REMOTE_SWITCH)) != f'RemoteConfig.snapshot.isFeatureOn("{SPOTLIGHT_KEY}", default: true)':
        raise ValueError("the spotlight switch is read somewhere other than its one property")
    config_kept, config_code = scan(config, keep_literals=True), scan(config, keep_literals=False)
    if len(re.findall(rf"\blet\s+{SPOTLIGHT_KEY}\s*:\s*Bool\?", block(config_code, FEATURES))) != 1:
        raise ValueError("the remote configuration's Features does not declare the spotlight switch")
    puts = FEATURE_PUT.findall(block(config_kept, FEATURES_MAP))
    if [key for key, _ in puts].count(SPOTLIGHT_KEY) != 1 or (SPOTLIGHT_KEY, SPOTLIGHT_KEY) not in puts:
        raise ValueError("the remote configuration does not keep the spotlight switch under the key the writer reads")
    if config_kept.count(DID_INSTALL) != 1:
        raise ValueError("the remote configuration does not name the announcement of a new configuration")
    announce = block(config_kept, INSTALL_AND_ANNOUNCE)
    posts = [match.start() for match in re.finditer(re.escape(DID_INSTALL_POST), announce)]
    if config_kept.count(DID_INSTALL_POST) != 1 or len(posts) != 1:
        raise ValueError("a new configuration is not announced exactly once, where it is installed")
    if not any(opening < posts[0] < end and SOURCE_INDEX_POST in announce[opening:end]
               for opening, end in main_actor_runs(announce)):
        raise ValueError("a new configuration is not announced on the main actor beside the existing announcement")


def remote_observer_contract(writer: str) -> None:
    """A new remote configuration republishes only when it turns the spotlight switch the other way.

    The observer has the settings observer's form: the main queue and `MainActor.assumeIsolated`. It compares the
    switch with the value the last composition read, recorded where the layout reads it, and publishes only on a
    difference, so the configuration installed at every launch and every refresh wakes nothing by itself.
    """
    code = scan(writer, keep_literals=False)
    if not main_actor_function(code, "installRemoteConfigObserver"):
        raise ValueError("the remote configuration observer is not installed on the main actor")
    if squeeze(block(code, INSTALL_REMOTE)) != REMOTE_OBSERVER:
        raise ValueError("the remote configuration observer does not republish only on a changed switch")
    installs = calls(code, "installRemoteConfigObserver")
    if len(installs) != 1 or enclosing(code, installs[0][0]) != "publishCurrent":
        raise ValueError("the remote configuration observer is not installed by publishCurrent alone")
    composed = squeeze(block(code, COMPOSE_PARTS))
    if len(REMOTE_RECORD.findall(code)) != 1 or REMOTE_KEPT not in composed:
        raise ValueError("the switch compared is not recorded once, where the composition reads it")
    if not 0 <= composed.find(REMOTE_USED) < composed.find(REMOTE_KEPT) or "remoteSpotlightOn: remoteOn" not in composed:
        raise ValueError("the switch recorded is not the one the layout was decided under")


@check("clear() empties the shelf, forgets everything kept for it, and only the two sign-out paths call it")
def _() -> None:
    clear_contract(read(WRITER), read(PLAN), app_sources())


@check("a clear that keeps an offer, a retained copy, a PIN choice, the salt or the wide folder, or a third caller, is refused")
def _() -> None:
    writer, plan, sources = read(WRITER), read(PLAN), app_sources()
    for kept in ("        forYouOffer = .pending\n", "        forYouOfferProfileID = nil\n",
                 "        retainedRecommendations = nil\n"):
        rejects(clear_contract, changed(writer, kept, ""), plan, sources)
    rejects(clear_contract, changed(writer, "        retainedRecommendations = nil\n        retainedRecommendationsLoaded = true\n",
                                    "        retainedRecommendations = nil\n"), plan, sources)
    rejects(clear_contract, changed(writer, "        if !TopShelfRecommendationStore.clear() {",
                                    "        if !TopShelfRecommendationStore.load().isEmpty {"), plan, sources)
    rejects(clear_contract, changed(writer, " || key == pinOptInSaltKey", ""), plan, sources)
    rejects(clear_contract, changed(writer, "key.hasPrefix(pinnedProfileVisibleKeyPrefix) || ", ""), plan, sources)
    rejects(clear_contract, changed(writer, "        publishEmpty(.explicitClear)\n",
                                    "        publishEmpty(.staleIntent)\n"), plan, sources)
    rejects(clear_contract, writer, changed(plan, "return reason != .staleIntent",
                                            "return reason != .staleIntent && reason != .explicitClear"), sources)
    rejects(clear_contract, changed(writer, "        widePrefetchTask?.cancel()\n        widePrefetchTask = nil\n"
                                            "        guard clear else { return }\n",
                                    "        guard clear else { return }\n        widePrefetchTask?.cancel()\n"
                                    "        widePrefetchTask = nil\n"), plan, sources)
    rejects(clear_contract, changed(writer, EMPTY_CONTENT, EMPTY_CONTENT.replace("recommended: []",
                                                                                "recommended: lastPublishedRecommended")),
            plan, sources)
    rejects(clear_contract, changed(writer, "{ publishEmpty(.authBoundary); publishCurrent() }",
                                    "{ clear(); publishCurrent() }"), plan, sources)
    rejects(clear_contract, writer, plan, {**sources, "app/SourcesTV/HomeView.swift": read(HOME)
                                           + "\nfunc wipeShelf() { TopShelfSnapshotWriter.clear() }\n"})


@check("both sign-out paths clear the shelf on Apple TV only, VortX where its signed-out state is published")
def _() -> None:
    sign_out_contract(read(SYNC_MANAGER), read(STREMIO_ACCOUNT))


@check("a clear outside a tvOS condition, at VortX signOut's entry, before the signed-out state, or missing, is refused")
def _() -> None:
    sync, account = read(SYNC_MANAGER), read(STREMIO_ACCOUNT)
    call = "TopShelfSnapshotWriter.clear()\n"
    rejects(sign_out_contract, changed(sync, SYNC_CLEAR, "                " + call), account)
    rejects(sign_out_contract, changed(sync, SYNC_CLEAR, SYNC_CLEAR.replace(TVOS_ONLY, "#if !os(macOS)")), account)
    rejects(sign_out_contract, changed(changed(sync, SYNC_CLEAR, ""), "        let fence = beginCredentialOwnerIntent()\n",
                                       "        let fence = beginCredentialOwnerIntent()\n        #if os(tvOS)\n"
                                       "        " + call + "        #endif\n"), account)
    rejects(sign_out_contract, changed(changed(sync, SYNC_CLEAR, ""), "        CredentialSignOutCoordinator.complete(\n",
                                       "        #if os(tvOS)\n        " + call + "        #endif\n"
                                       "        CredentialSignOutCoordinator.complete(\n"), account)
    rejects(sign_out_contract, changed(changed(sync, SYNC_CLEAR, ""), "                self.stopRealtime()\n",
                                       "                self.stopRealtime()\n" + SYNC_CLEAR), account)
    rejects(sign_out_contract, sync, changed(account, ACCOUNT_CLEAR, ""))
    rejects(sign_out_contract, sync, changed(account, ACCOUNT_CLEAR, "        " + call))


@check("the remote spotlight switch is declared, kept and read under one key with the default on, and announced")
def _() -> None:
    remote_switch_contract(read(REMOTE_CONFIG), read(WRITER))


@check("a switch the configuration drops, another key, the default off or a missing announcement is refused")
def _() -> None:
    config, writer = read(REMOTE_CONFIG), read(WRITER)
    read_line = f'isFeatureOn("{SPOTLIGHT_KEY}", default: true)'
    put_line = f'            put("{SPOTLIGHT_KEY}", f.{SPOTLIGHT_KEY})\n'
    rejects(remote_switch_contract, changed(config, f"        let {SPOTLIGHT_KEY}: Bool?",
                                            f"        let {SPOTLIGHT_KEY}On: Bool?"), writer)
    rejects(remote_switch_contract, changed(config, put_line, ""), writer)
    rejects(remote_switch_contract, changed(config, put_line, put_line.replace(f'"{SPOTLIGHT_KEY}"', '"topShelfSpotLight"')),
            writer)
    rejects(remote_switch_contract, config, changed(writer, read_line, read_line.replace("true", "false")))
    rejects(remote_switch_contract, config, changed(writer, read_line, read_line.replace(SPOTLIGHT_KEY, "topShelfSpotLight")))
    rejects(remote_switch_contract, changed(config, "            " + DID_INSTALL_POST + "\n", ""), writer)
    outside = changed(changed(config, "            " + DID_INSTALL_POST + "\n", ""),
                      "        await MainActor.run { () -> Void in\n            NotificationCenter.default.post(\n",
                      "        NotificationCenter.default.post(name: Self.didInstall, object: nil)\n"
                      "        await MainActor.run { () -> Void in\n            NotificationCenter.default.post(\n")
    rejects(remote_switch_contract, outside, writer)


@check("a new remote configuration republishes only when the spotlight switch differs from the one last used")
def _() -> None:
    remote_observer_contract(read(WRITER))


@check("an observer that republishes on every configuration, compares nothing recorded, or is never installed is refused")
def _() -> None:
    writer = read(WRITER)
    compare = "                guard let used = lastRemoteSpotlightOn, used != remoteSpotlightOn else { return }\n"
    rejects(remote_observer_contract, changed(writer, compare, ""))
    rejects(remote_observer_contract, changed(writer, compare, compare.replace(", used != remoteSpotlightOn", "")))
    rejects(remote_observer_contract, changed(writer, "        " + REMOTE_KEPT + "\n", ""))
    rejects(remote_observer_contract, changed(writer, "        " + REMOTE_KEPT + "\n",
                                              "        lastRemoteSpotlightOn = remoteSpotlightOn\n"))
    rejects(remote_observer_contract, changed(writer, "        installRemoteConfigObserver()\n", ""))
    rejects(remote_observer_contract, changed(writer, "            MainActor.assumeIsolated { () -> Void in\n"
                                                      "                // Stays in this main-queue delivery turn: a "
                                                      "configuration is installed once, not in bursts.\n" + compare,
                                              "            Task { @MainActor in\n" + compare))


# One address is fetched by one task at a time

IN_FLIGHT = "@MainActor private static var wideFetchesInFlight: Set<String> = []"
CLAIM_BUSY = "if wideFetchesInFlight.contains(address) { return .busy }"
CLAIM_HOLD = "wideFetchesInFlight.insert(address) return .fetch(temporary)"
STEP_TAIL = ("let step = await fetchAndCommit(address, into: temporary, slots: slots, profileID: profileID, "
             "generation: generation, seconds: remaining, pixelWidth: pixelWidth, titleJob: titleJob) "
             "await MainActor.run { () -> Void in releaseWideFetch(address) } return step")
WIDE_STEP = "private static func wideStep("
CLAIM_WHEN_FREE = "private static func claimWhenFree("
FREE_GUARD = ("case .busy = claim", "slots != nil", "!Task.isCancelled", "waited + wideBusyPoll < seconds")


def wide_in_flight_contract(writer: str) -> None:
    """Two tasks of this process never fetch the same address into its one temporary file at the same time.

    The claim, on the main actor, answers `busy` for an address another task holds, after the ownership check and
    after a stored file, which is still answered as stored. A claim that hands out the temporary file records the
    address, and the task that claimed it releases it on the main actor once the file is committed or removed, on
    every way the fetch can end. A pass that finds its address busy asks again while its time lasts, so it picks up
    the file the other task stores; the playback prefetch does not wait.
    """
    code = scan(writer, keep_literals=False)
    if IN_FLIGHT not in squeeze(code):
        raise ValueError("the writer keeps no set of the addresses being fetched")
    claim = squeeze(block(code, CLAIM_WIDE))
    if not claim.find("isStoredWideFile(") < claim.find(CLAIM_BUSY) < claim.find(CLAIM_HOLD):
        raise ValueError("the claim does not answer busy after a stored file, or hands out a file without holding it")
    held = [enclosing(code, index) for index, _ in calls(code, "wideFetchesInFlight.insert")]
    freed = [enclosing(code, index) for index, _ in calls(code, "wideFetchesInFlight.remove")]
    if held != ["claimWideFetch"] or freed != ["releaseWideFetch"] or not main_actor_function(code, "releaseWideFetch"):
        raise ValueError("an address is held or freed somewhere other than the claim and the release")
    released = calls(code, "releaseWideFetch")
    if len(released) != 1 or enclosing(code, released[0][0]) != "wideStep" or \
            not inside(main_actor_runs(code), released[0][0]):
        raise ValueError("a claimed address is released outside the step that claimed it")
    step = squeeze(block(code, WIDE_STEP))
    if not step.endswith(STEP_TAIL):
        raise ValueError("a claimed address is not released after every end of its fetch")
    fetched = [enclosing(code, index) for index, _ in calls(code, "fetchWithinBudget")]
    if fetched != ["fetchAndCommit"] or [enclosing(code, i) for i, _ in calls(code, "fetchAndCommit")] != ["wideStep"]:
        raise ValueError("an address is fetched without its claim and release")
    condition, _ = guard_condition(block(code, CLAIM_WHEN_FREE), 0)
    for needed in FREE_GUARD:
        if needed not in squeeze(condition):
            raise ValueError(f"a busy address is waited for without {needed}")


@check("one address is fetched by one task at a time, and a pass waits for the other task's file")
def _() -> None:
    wide_in_flight_contract(read(WRITER))


@check("a claim that does not hold its address, a release that can be skipped, or a prefetch that waits is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(wide_in_flight_contract, changed(writer, "        if wideFetchesInFlight.contains(address) { return .busy }\n", ""))
    rejects(wide_in_flight_contract, changed(writer, "        wideFetchesInFlight.insert(address)\n", ""))
    rejects(wide_in_flight_contract, changed(writer, "        await MainActor.run { () -> Void in releaseWideFetch(address) }\n",
                                             ""))
    rejects(wide_in_flight_contract, changed(writer, "            guard case .busy = claim, slots != nil,",
                                             "            guard case .busy = claim,"))


# The playback prefetch outlives the passes around it

CANCEL_WIDE_PASS = "private static func cancelWidePass()"
IN_USE = "private static func wideFilesInUse()"
FINISH_PRUNE = ("TopShelfSnapshot.pruneWideArtwork(keeping: wideFilesNamed(by: slots).union(wideFilesInUse()), "
                "inContainer: container)")
PREFETCH_FENCE = "widePrefetchTask?.cancel() widePrefetchGeneration &+= 1 widePrefetchAddress = address " \
                 "let generation = widePrefetchGeneration"


def prefetch_survives_contract(writer: str) -> None:
    """Starting a pass stops only the pass, and no prune takes the prefetched file or a file still being written.

    The prefetch of the playing title has a fence of its own, advanced when another prefetch replaces it and when
    the pass and the prefetch are cancelled together, never by a pass starting. Every prune at the end of a pass
    keeps, besides what the slots can name, the stored file of the address the prefetch asked for and the temporary
    file of every address a task is fetching now, so the title already has its file when it reaches the first slot.
    """
    code = scan(writer, keep_literals=False)
    start = block(code, START_WIDE)
    if "cancelWidePass()" not in start or mentions(start, "cancelWide"):
        raise ValueError("starting a pass stops more than the pass")
    if "widePrefetch" in block(code, CANCEL_WIDE_PASS):
        raise ValueError("stopping the pass touches the prefetch")
    if PREFETCH_FENCE not in squeeze(block(code, PREFETCH)) or mentions(block(code, PREFETCH), "wideGeneration"):
        raise ValueError("the prefetch is not fenced by a generation of its own")
    if FINISH_PRUNE not in squeeze(block(code, FINISH_WIDE)):
        raise ValueError("the end of a pass prunes the prefetched file or a file still being written")
    in_use = block(code, IN_USE)
    for name in ("widePrefetchAddress", "wideFetchesInFlight", "temporaryWideArtworkURL", "preferredWideFile"):
        if not mentions(in_use, name):
            raise ValueError(f"the files kept whatever the slots do not include {name}")
    if not main_actor_function(code, "wideFilesInUse"):
        raise ValueError("the files in use are read off the main actor")


@check("starting a pass leaves the prefetch running, and no prune takes its file or a file being written")
def _() -> None:
    prefetch_survives_contract(read(WRITER))


@check("a pass start that cancels the prefetch, or a prune that drops the files in use, is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(prefetch_survives_contract, changed(writer, "        cancelWidePass()\n        let generation = wideGeneration\n",
                                                "        cancelWide(clear: false)\n        let generation = wideGeneration\n"))
    rejects(prefetch_survives_contract, changed(writer, ".union(wideFilesInUse())", ""))
    rejects(prefetch_survives_contract, changed(writer,
            "widePrefetchAddress,\n           let file = TopShelfSnapshot.preferredWideFile",
            "widePrefetchAddress,\n           let file = TopShelfSnapshot.wideArtworkURL"))
    rejects(prefetch_survives_contract, changed(writer, "        widePrefetchGeneration &+= 1\n        widePrefetchAddress = address\n",
                                                "        widePrefetchAddress = address\n"))


# On a group other apps can read, a publication that runs no pass prunes the wide folder itself

SIGNER_PRUNE = "private static func pruneSignerWideFolder("
SIGNER_PRUNE_GUARD = ("TopShelfSnapshot.appGroupSource == .signer", "wideTask == nil")
PASS_GUARD = "guard requested == .spotlight,"
NAMED_PRUNE = "pruneSignerWideFolder(keeping: TopShelfSnapshot.wideArtworkNamed(by: written))"
UNKNOWN_OWNER = "if wideFolderOwner == nil {"
HELD_PASS = "guard !holdsWidePass() else {"
HELD_PRUNE = "pruneSignerWideFolder(keeping: wideFilesNamed(by: parts.slots))"


def signer_prune_contract(writer: str) -> None:
    """On a signer group the wide folder never keeps a file the snapshot no longer names, pass or no pass.

    A pass prunes the folder when it commits. A publication that runs no pass (the rows the viewer chose, the remote
    switch off, a service part or no slots) cancels any pass and then prunes the folder to the wide files the
    content just written names. The first composition of a process, which does not know whose files the folder
    holds, prunes it to the files its slots can name before anything is published. A publication whose pass has to
    wait prunes it to the files its slots can name, because the wait can last hours. All go through one helper that
    acts only on a signer group and only while no pass runs, so nothing a running pass could still store is lost.
    """
    code = scan(writer, keep_literals=False)
    helper = block(code, SIGNER_PRUNE)
    condition, _ = guard_condition(helper, 0)
    for needed in SIGNER_PRUNE_GUARD:
        if needed not in squeeze(condition):
            raise ValueError(f"the signer prune runs without {needed}")
    if not main_actor_function(code, "pruneSignerWideFolder"):
        raise ValueError("the signer prune runs off the main actor")
    parts = block(code, COMPOSE_PARTS)
    otherwise = parts.index("else {", parts.index(PASS_GUARD))
    branch = squeeze(parts[otherwise:closing(parts, otherwise + len("else "))])
    if NAMED_PRUNE not in branch or "cancelWide(clear: false)" not in branch or \
            not branch.find("cancelWide(clear: false)") < branch.find(NAMED_PRUNE):
        raise ValueError("a publication that runs no pass does not prune to the files it wrote, after the pass stops")
    if "let written = publish(" not in squeeze(parts):
        raise ValueError("the signer prune does not read what the write reports")
    rows = block(code, COMPOSE_ROWS)
    if UNKNOWN_OWNER not in rows or "pruneSignerWideFolder(" not in block(rows, UNKNOWN_OWNER):
        raise ValueError("a folder of unknown owner is not pruned on the first composition")
    if not rows.find("let slots =") < rows.find(UNKNOWN_OWNER) < rows.find("composeAndPublish(parts"):
        raise ValueError("a folder of unknown owner is pruned before its slots are known or after the publication")
    if HELD_PASS not in parts or HELD_PRUNE not in squeeze(block(parts, HELD_PASS)):
        raise ValueError("a publication whose pass waits leaves the pictures of titles that left the shelf")
    if len(calls(code, "pruneSignerWideFolder")) != 3:
        raise ValueError("the signer prune is called somewhere other than these three places")


@check("on a signer group a publication that runs no pass, or a first composition, prunes the wide folder")
def _() -> None:
    signer_prune_contract(read(WRITER))


@check("a signer prune for every group, during a pass, or missing from either place is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(signer_prune_contract, changed(writer, "TopShelfSnapshot.appGroupSource == .signer, wideTask == nil,",
                                           "wideTask == nil,"))
    rejects(signer_prune_contract, changed(writer, "TopShelfSnapshot.appGroupSource == .signer, wideTask == nil,",
                                           "TopShelfSnapshot.appGroupSource == .signer,"))
    rejects(signer_prune_contract, changed(writer, "            " + NAMED_PRUNE + "\n", ""))
    rejects(signer_prune_contract, changed(writer, "            pruneSignerWideFolder(keeping: wideFilesNamed(by: slots))\n",
                                           ""))
    rejects(signer_prune_contract, changed(writer, "            " + HELD_PRUNE + "\n", ""))
    rejects(wide_fence_contract, changed(writer, "            " + NAMED_PRUNE + "\n",
                                         "            " + NAMED_PRUNE + "\n            TopShelfSnapshot.pruneWideArtwork("
                                         "keeping: [], inContainer: URL(fileURLWithPath: \"/\"))\n"))


# Wide pictures of a shared group wait in the app's own storage, for one holder only

SHELTER = ROOT / "app/SourcesTV/TopShelfWideShelter.swift"
SHELTER_LEAVE = "shelterWide(onEmpty: reason)"
SHELTER_RETURN = "            returnShelteredWide(to: holder, slots: slots)\n"
SHELTER_START = "TopShelfSnapshotWriter.removeLeftoverWideArt()"
HOLDER_KEPT = "        wideFolderOwner = owner\n        wideHolder = holder\n"
HOLDER_PARTS = ("mark.epoch", "mark.scope.storageNamespace", "profiles.activeID", "gateInput(profiles: profiles)")


def wide_shelter_contract(writer: str, shelter: str, app: str) -> None:
    """Pictures leave the shared folder before it is wiped, and return only before the first prune of a composition.

    Every empty publication passes the shelter, so a reason that keeps nothing also empties the app's own storage.
    The holder is read when titles are composed and names profile, account stay and gate. A new process starts with
    an empty storage. The shelter moves whole folders only: it never opens, copies or lists a picture itself.
    """
    code = scan(writer, keep_literals=False)
    empty = squeeze(block(code, PUBLISH_EMPTY))
    if not 0 <= empty.find(SHELTER_LEAVE) < empty.find("cancelWide(clear:"):
        raise ValueError("an empty publication wipes the shared folder before its pictures could move")
    rows = block(code, COMPOSE_ROWS)
    if not 0 <= rows.find("returnShelteredWide(") < rows.find("pruneSignerWideFolder("):
        raise ValueError("kept pictures do not return before the shared folder is pruned")
    if HOLDER_KEPT not in writer or "wideHolder = nil" not in block(code, CANCEL_WIDE):
        raise ValueError("the holder does not begin with a composition and end with the wipe")
    holder = squeeze(block(writer, "private static func currentWideHolder("))
    for part in HOLDER_PARTS:
        if part not in holder:
            raise ValueError(f"the holder does not name {part}")
    if SHELTER_START not in block(scan(app, keep_literals=False), "init() {"):
        raise ValueError("a new process does not delete what an earlier one kept")
    kept = scan(shelter, keep_literals=False)
    for name in ("Data", "FileManager", "copyItem", "contentsOfDirectory", "UserDefaults", "UIImage"):
        if mentions(kept, name):
            raise ValueError(f"the shelter reaches {name}")


@check("wide pictures of a shared group wait in the app's own storage for one profile, account stay and gate")
def _() -> None:
    wide_shelter_contract(read(WRITER), read(SHELTER), read(APP_SHELL))


@check("a shelter that is skipped, keeps for a holder that names less, or survives a new process is refused")
def _() -> None:
    writer, shelter, app = read(WRITER), read(SHELTER), read(APP_SHELL)
    rejects(wide_shelter_contract, changed(writer, "        " + SHELTER_LEAVE + "\n", ""), shelter, app)
    rejects(wide_shelter_contract, changed(writer, SHELTER_RETURN, ""), shelter, app)
    rejects(wide_shelter_contract, changed(writer, "        wideHolder = nil\n", ""), shelter, app)
    rejects(wide_shelter_contract, changed(writer, "\\(mark.epoch):", ""), shelter, app)
    rejects(wide_shelter_contract, writer, shelter, changed(app, "        " + SHELTER_START + "\n", ""))


# No pass beside a full player, a moving preview or an account merge

HELD_CLAIM = "if slots != nil, holdsWidePass() { return .held }"
WAIT_READS = ("FullscreenPlaybackGate.shared.playerActive", "movingPreviews.isEmpty", "hasPendingTopShelfSync")


def wide_wait_contract(writer: str) -> None:
    """A pass asks before it starts and before each picture, and nothing polls for the end of the wait."""
    code = scan(writer, keep_literals=False)
    parts = block(code, COMPOSE_PARTS)
    if not 0 <= parts.find(HELD_PASS) < parts.find("startWidePass("):
        raise ValueError("a pass starts without asking whether it has to wait")
    claim = squeeze(block(code, CLAIM_WIDE))
    if not 0 <= claim.find("return .stored") < claim.find(HELD_CLAIM) < claim.find(CLAIM_HOLD):
        raise ValueError("a running pass does not ask before each picture it would make")
    wait = squeeze(block(code, "private static var widePassWait:"))
    for name in WAIT_READS:
        if name not in wait:
            raise ValueError(f"the wait does not read {name}")
    for anchor in ("private static func holdsWidePass()", "private static func resumeWidePass()"):
        for name in ("Timer", "sleep", "asyncAfter", "while"):
            if mentions(block(code, anchor), name):
                raise ValueError("the wait polls")


@check("a wide-art pass asks before it starts and before each picture whether it has to wait")
def _() -> None:
    wide_wait_contract(read(WRITER))


@check("a pass that does not ask, or a wait that ignores one of its three causes, is refused")
def _() -> None:
    writer = read(WRITER)
    rejects(wide_wait_contract, changed(writer, "        " + HELD_CLAIM + "\n", ""))
    rejects(wide_wait_contract, changed(writer, HELD_PASS, "guard true else {"))
    for name in WAIT_READS:
        rejects(wide_wait_contract, changed(writer, name, "ignored"))


# A wide image is encoded at the width of this Apple TV's display

WIDE_WIDTH = "private static var wideStoredPixelWidth: Int {"
WIDTH_READ = "UIScreen.main.nativeBounds"
WIDTH_RULE = "TopShelfWideArtFetcher.storedPixelWidth(forDisplayWidth:"
FETCH_WIDTH = "maxPixelWidth: pixelWidth"
EXAMINE_WIDTH = "maxPixelWidth: maxPixelWidth"
FETCH_EXAMINE_WIDTH = "body: body, logo: logo,\n                                            maxPixelWidth: maxPixelWidth)"
QUEUE_EXAMINE_WIDTH = "maxPixelWidth: maxPixelWidth, logo: logo, ticket: ticket"


def wide_width_contract(writer: str, fetcher: str) -> None:
    """Every wide image is decoded and encoded at the width of this Apple TV's display, never at the fixed bound.

    The writer reads the display's native width on the main actor and hands the fetcher the width the fetcher's
    own rule gives for it, so a 1080p Apple TV never decodes or stores a 4K image it cannot show. The pass and the
    prefetch both read it, and the fetcher encodes at the width it is handed.
    """
    code = scan(writer, keep_literals=False)
    width = squeeze(block(code, WIDE_WIDTH))
    if WIDTH_READ not in width or WIDTH_RULE not in width:
        raise ValueError("the stored width is not read from the display through the fetcher's rule")
    if not re.search(r"@MainActor\s*private\s+static\s+var\s+wideStoredPixelWidth", code):
        raise ValueError("the display's width is read off the main actor")
    titled = calls(code, "TopShelfWideArtFetcher.renderTitle")
    if len(titled) != 1 or FETCH_WIDTH not in squeeze(titled[0][1]):
        raise ValueError("the title fallback must use the width of the display")
    fetched = calls(code, "TopShelfWideArtFetcher.fetch")
    if len(fetched) != 1 or FETCH_WIDTH not in squeeze(fetched[0][1]):
        raise ValueError("the fetcher is not handed the width read for this display")
    if mentions(code, "maxPixelWidth") and "TopShelfWideArtFetcher.maxPixelWidth" in code:
        raise ValueError("the writer encodes at the fixed bound instead of the display's width")
    for anchor in (START_WIDE, PREFETCH):
        if "wideStoredPixelWidth" not in block(code, anchor):
            raise ValueError(f"{anchor.split()[-1]} does not read the display's width")
    fetcher_code = scan(fetcher, keep_literals=False)
    for anchor, name in ((FETCH, "examineOffPool"), (OFF_POOL, "examine")):
        examined = calls(block(fetcher_code, anchor), name)
        if len(examined) != 1 or EXAMINE_WIDTH not in squeeze(examined[0][1]):
            raise ValueError("the fetcher does not encode at the width it is handed")


@check("a wide image is encoded at the width the display's own size gives, read on the main actor")
def _() -> None:
    wide_width_contract(read(WRITER), read(FETCHER))


@check("a writer that encodes at the fixed 4K bound, or a fetcher that ignores the width it is handed, is refused")
def _() -> None:
    writer, fetcher = read(WRITER), read(FETCHER)
    for anchor in ("TopShelfWideArtFetcher.fetch(", "TopShelfWideArtFetcher.renderTitle("):
        start = writer.index(anchor)
        end = writer.index(FETCH_WIDTH, start) + len(FETCH_WIDTH)
        call = writer[start:end]
        rejects(wide_width_contract, changed(writer, call, call.replace(
            FETCH_WIDTH, "maxPixelWidth: TopShelfWideArtFetcher.maxPixelWidth")), fetcher)
    rejects(wide_width_contract, changed(writer, "@MainActor " + WIDE_WIDTH, WIDE_WIDTH), fetcher)
    rejects(wide_width_contract, writer, changed(fetcher, FETCH_EXAMINE_WIDTH,
                                                 "body: body,\n                                            "
                                                 "maxPixelWidth: Self.maxPixelWidth)"))
    rejects(wide_width_contract, writer, changed(fetcher, QUEUE_EXAMINE_WIDTH,
                                                 "maxPixelWidth: Self.maxPixelWidth, ticket: ticket"))


# The workflow runs this contract

WORKFLOW = ROOT / ".github/workflows/source-contracts.yml"
THIS_CONTRACT = "scripts/tests/test_top_shelf_plus_contract.py"
NEIGHBOUR_CONTRACT = "scripts/tests/test_tv_hidden_up_reveal.py"
PATH_FILTER = '      - "{}"\n'
RUN_LINE = "      - run: python3 {}\n"


def workflow_contract(workflow: str) -> None:
    """The source-contracts workflow starts when this file changes, and runs it.

    The file is listed under both path filters, for a pull request and for a push, and is run once, under the
    same condition as the Python contract beside it. A contract that no workflow runs protects nothing.
    """
    if workflow.count(PATH_FILTER.format(THIS_CONTRACT)) != 2:
        raise ValueError("the workflow does not list this contract under both of its path filters")
    lines = workflow.split("\n")

    def condition(contract: str) -> str:
        runs = [i for i, line in enumerate(lines) if line + "\n" == RUN_LINE.format(contract)]
        if len(runs) != 1:
            raise ValueError(f"the workflow does not run {contract} exactly once")
        following = "".join(lines[runs[0] + 1:runs[0] + 2])
        if not following.strip().startswith("if:"):
            raise ValueError(f"the run of {contract} has no condition")
        return following

    if condition(THIS_CONTRACT) != condition(NEIGHBOUR_CONTRACT):
        raise ValueError("this contract does not run under the same condition as the contract beside it")


@check("the source-contracts workflow lists this contract under both path filters and runs it")
def _() -> None:
    workflow_contract(read(WORKFLOW))


@check("a workflow that never runs this contract, or does not start when it changes, is refused")
def _() -> None:
    workflow = read(WORKFLOW)
    run = RUN_LINE.format(THIS_CONTRACT)
    rejects(workflow_contract, changed(workflow, run, run.replace("- run: ", "# - run: ")))
    listed = PATH_FILTER.format(THIS_CONTRACT)
    once = workflow.replace(listed, "", 1)
    if once.count(listed) != 1:
        raise ValueError("expected two path filter entries to build a broken copy from")
    rejects(workflow_contract, once)
    always = changed(workflow, run, run + "        if: ${{ always() }}\n")
    rejects(workflow_contract, always)


def sync_refresh_contract(writer: str, bridge: str, facade: str) -> None:
    """An in-flight merge grants no new read and cannot publish before the matching profile projection."""
    writer, bridge, facade = [scan(source, keep_literals=True) for source in (writer, bridge, facade)]

    def ordered(source: str, function: str, *terms: str) -> None:
        remaining = squeeze(block(source, function))
        for term in terms:
            if term not in remaining:
                raise ValueError(f"{function} no longer enforces {term}")
            remaining = remaining.split(term, 1)[1]

    ordered(writer, PUBLISH_EMPTY, "syncRefresh = nil",
            "if reason == .staleIntent && retainDuringLocalSync() { return }",
            "selectedIntent = nil", "verifiedLocalSettings = nil", "lastComposition = nil", "publish(")
    ordered(writer, "func previousLocalTarget(", "profile.id == profiles.activeID", "intent.source == .local",
            "intent.context.nativeTarget", "intent.context.preferences.source == .local",
            "intent.context.preferences == ContinueWatchingPreferences.value(",
            "source: profile.discovery?.continueWatchingSource,", "window: profile.discovery?.continueWatchingWindow)",
            "HomeContinueWatchingSelection.awaitsRecapture(intent)", "settings == currentSettings()",
            "parts.profileID == profile.id", "parts.continueWatchingIsLocal",
            "!parts.gate.isClosed", "parts.gate == currentGate()", "parts.catalogAccess?.isCurrent != false",
            "return target")
    ordered(writer, "func retainDuringLocalSync(", "core.hasUnappliedTopShelfProfile ? nil : previousLocalTarget()",
            "deferTopShelfRefresh(profileID: profile.id, matching: target", "guard syncRefresh == token",
            "publishCurrent()", "guard !core.hasUnappliedTopShelfProfile",
            "publicationSnapshot(core: core, profiles: .shared).intent.isCurrent()", "queueFreshPublication()",
            "let retain = target != nil && !core.hasUnappliedTopShelfProfile", "return retain")
    ordered(bridge, "func deferTopShelfRefresh(", "selection.activeID == profileID",
            "CredentialScopeRegistry.shared.isCurrent(capture)", "nativePublishedAccountGeneration",
            "if let target", "sessionGeneration: nativeInstallGeneration", "accountGeneration: account",
            "PlaybackMutationOwnershipPolicy.allowsNative(target, binding: binding)", "facade.whenTopShelfSyncSettles(")
    ordered(facade, "func whenTopShelfSyncSettles(", "!closed", "!checkpointReopenRequired",
            "pendingOwnerTransitions == 0", "pendingSyncMerges > 0 || pendingShelfProjection != nil",
            "accountEpoch == account", 'values["native_state"]?["activeProfileId"] == .string(profileID.uuidString)',
            "topShelfAfterSync = refresh")
    ordered(facade, "func releaseSyncMerge(", "pendingSyncMerges -= 1", "deliverShelfRefreshIfReady()")
    ordered(facade, "func deliverShelfRefreshIfReady(", "pendingSyncMerges == 0, pendingShelfProjection == nil",
            "topShelfAfterSync = nil", "DispatchQueue.main.async(execute: refresh)")
    ordered(facade, "func didApplyShelfProjection(", "let revision, revision == pendingShelfProjection",
            "pendingShelfProjection = nil", "deliverShelfRefreshIfReady()")
    ordered(facade, "func enqueueMutation(", "fields.forEach { self.values[$0.key] = $0.value }",
            "if syncMerge { self.pendingShelfProjection = UUID() }", "self.releaseSyncMerge(syncMerge)")
    ordered(bridge, "func refreshNativeProfiles(", "let shelfProjection = facade.topShelfProjection",
            "facade.profileSnapshot()", "ProfileStore.shared.applyNativeProfiles(",
            "nativePublishedAccountGeneration = snapshot.generation", "facade.didApplyShelfProjection(shelfProjection)")
    for entry in ("mergeNativeOwnerHistoryPeer", "mergeNativeAccountDocumentReceipt", "mergeNativeSyncDocument"):
        ordered(bridge, "func " + entry + "(", "defer { protectTopShelfAfterMerge(", "try refreshNativeProfiles()")
    ordered(writer, PUBLISH_CURRENT, "guard snapshot.intent.isCurrent()", "guard !CoreBridge.shared.hasUnappliedTopShelfProfile",
            "selectedIntent = snapshot.intent")
    ordered(bridge, "func scheduleNativeLegacyBoard(", "self.shelfCatalogBoard = nil", "self.boardRows = sample.rows",
            'field: "board"', 'field: "ctx"', 'field: "addon_management"', "self.shelfCatalogBoard = sample.shelf")
    ordered(bridge, "func prepareNativeLegacyBoard(", 'receipt.values["board"]',
            "NativeShelfCatalogBoard(receipt: receipt, board: board)")
    ordered(writer, COMPOSE_ROWS, "CatalogAccess()", "recommendedCandidates(gate:",
            "catalogAccess: picked.source == .catalogs ? catalogAccess : nil", "lastComposition = parts")
    ordered(writer, OWNS_WIDE, "lastWideSlots == slots", "lastComposition?.catalogAccess?.isCurrent != false")
    ordered(writer, OWNS_COMPOSITION, "selectedIntent?.isCurrent() == true", "!CoreBridge.shared.hasUnappliedTopShelfProfile",
            "parts.catalogAccess?.isCurrent != false")
    ordered(writer, COMPOSE_PARTS, "guard !CoreBridge.shared.hasUnappliedTopShelfProfile",
            "parts.catalogAccess?.isCurrent != false", "queueFreshPublication()",
            "return", "publish(composed.content")
    ordered(writer, "func queueFreshPublication(", "syncRefresh = token", "DispatchQueue.main.async",
            "guard syncRefresh == token", "syncRefresh = nil", "publishCurrent()")
    ordered(writer, "func refreshFromSettings(", "lastAttemptResult = nil", "publishCurrent()",
            "result != .written", "result != .unchanged", "if syncRefresh != nil", "guard lastAttemptResult != nil",
            "TopShelfSnapshot.readResult()")
    ordered(writer, PUBLISH_FUNCTION, "TopShelfSnapshot.writeOutcome(", "lastAttemptResult = result")
    ordered(writer, PUBLISH_EMPTY, "syncRefresh = nil", "needsProfileRefresh = reason == .staleIntent || reason == .historyUnavailable",
            "retainDuringLocalSync()", "selectedIntent = nil")
    ordered(writer, "func refreshPendingPublication(", "guard needsProfileRefresh || syncRefresh != nil",
            "!CoreBridge.shared.hasUnappliedTopShelfProfile", "publishCurrent()")
    ordered(writer, PUBLISH_CURRENT, "guard snapshot.intent.isCurrent()", "needsProfileRefresh = false",
            "guard gate.continueWatching", "publicationRows(for: snapshot, acknowledged: CoreBridge.shared.acknowledgedShelfItems(for:))",
            "publishEmpty(.historyUnavailable)", "let permitted = rows.excludingUnboundLive(LiveStationPrivacy.membership, always: true)",
            "shelfCandidates(from: permitted, source: selection.source)")
    ordered(writer, "func publicationRows(", "guard !snapshot.awaitsProducer", "snapshot.selection.source == .local",
            "snapshot.intent.isCurrent()", "let items = acknowledged(target)", "localItemsOverride: items",
            "!current.awaitsProducer", "current.intent == snapshot.intent", "current.intent.isCurrent()")
    ordered(bridge, "func acknowledgedShelfItems(", 'let field = "continue_watching_preview"',
            "nativePlaybackBinding(target)", "facade.topShelfProjection == nil", "facade.captureHostChange(fields: [field])",
            "receipt.profileID == profile.uuidString", "nativeLegacyDecode(CoreCWPreview.self, value: receipt.values[field])",
            "facade.acceptsChange(receipt, field: field)", "facade.topShelfProjection == nil",
            "nativePlaybackBinding(target)?.0 === facade", "return preview.items")
    ordered(bridge, "func publishNativeLegacyHistory(", "continueWatching = preview?.items",
            "if preview != nil, stillLatest", "recordAcceptedHistoryReceipt(", "TopShelfSnapshotWriter.refreshPendingPublication()")
    ordered(bridge, "func refreshNativeProfiles(", "facade.didApplyShelfProjection(shelfProjection)",
            "if projection.stillOwnsCurrentContext(core: self)", "TopShelfSnapshotWriter.refreshPendingPublication()")


@check("Home retries an unconfirmed publication and a pending sync can finish before suspension")
def _() -> None:
    shell = block(scan(read(APP_SHELL), keep_literals=False), WINDOW_SHELL)
    leaving = squeeze(block(shell, SCENE_BACKGROUND))
    if "TopShelfSnapshotWriter.prepareForHome() TopShelfSnapshotWriter.publishCurrent()" not in leaving:
        raise ValueError("returning to Home no longer retries an unconfirmed update through the gated publisher")
    writer = scan(read(WRITER), keep_literals=False)
    if "contentNotification.prepareForHome(publicationID: lastPublicationID, last: TopShelfSnapshot.lastProviderReceipt())" not in squeeze(block(writer, "func prepareForHome(")):
        raise ValueError("Home retry lost the last extension response or its publication identity")
    sync = squeeze(block(scan(read(SYNC_MANAGER), keep_literals=False), "func syncUpOnBackground("))
    for term in ("await self.flushBackgroundSync(", "if !Task.isCancelled, self.isCurrent(capture)",
                 "TopShelfSnapshotWriter.refreshPendingPublication()", "lease.finish()"):
        if term not in sync:
            raise ValueError(f"background recovery no longer checks {term} in order")
        sync = sync.split(term, 1)[1]
    if "TopShelfSnapshot.ProviderOutput.noContent(for: status)" not in scan(read(PROVIDER), keep_literals=False):
        raise ValueError("the extension no longer distinguishes unreadable snapshots from empty content")


SYNC_BRIDGE = ROOT / "app/SourcesShared/CoreBridge.swift"
SYNC_FACADE = ROOT / "app/SourcesShared/VortxNativeCoreFacade.swift"


@check("only same-owner local sync may keep a verified shelf, and only a projected revision may refresh it")
def _() -> None:
    sync_refresh_contract(read(WRITER), read(SYNC_BRIDGE), read(SYNC_FACADE))


@check("a bypass of profile, intent, write result or projection checks is refused")
def _() -> None:
    writer, bridge, facade = read(WRITER), read(SYNC_BRIDGE), read(SYNC_FACADE)
    for guard in ("reason == .staleIntent && ", "target != nil && !core.hasUnappliedTopShelfProfile",
                  "profile.discovery?.continueWatchingSource", "profile.discovery?.continueWatchingWindow",
                  "HomeContinueWatchingSelection.awaitsRecapture(intent)", "settings == currentSettings()",
                  "guard lastAttemptResult != nil", "lastAttemptResult = result"):
        rejects(sync_refresh_contract, changed(writer, guard, "true"), bridge, facade)
    rejects(sync_refresh_contract, writer, changed(bridge, "self.shelfCatalogBoard = nil", ""), facade)
    rejects(sync_refresh_contract, writer, changed(bridge, "self.shelfCatalogBoard = sample.shelf", ""), facade)
    rejects(sync_refresh_contract, changed(writer, "picked.source == .catalogs ? catalogAccess : nil", "nil"), bridge, facade)
    rejects(sync_refresh_contract, changed(writer, "lastComposition?.catalogAccess?.isCurrent != false", "true"), bridge, facade)
    rejects(sync_refresh_contract, writer, changed(bridge, "facade.didApplyShelfProjection(shelfProjection)", ""), facade)
    rejects(sync_refresh_contract, writer, bridge, changed(facade, "revision == pendingShelfProjection", "true"))
    rejects(sync_refresh_contract, writer, bridge, changed(facade, "pendingSyncMerges == 0, pendingShelfProjection == nil", "true"))


def main() -> int:
    passed = 0
    for name, function in CHECKS:
        try:
            function()
        except (ValueError, OSError) as error:
            print(f"FAIL  {name}: {error}")
            print(f"{passed}/{len(CHECKS)} checks passed")
            return 1
        passed += 1
        print(f"ok    {name}")
    print(f"{passed}/{len(CHECKS)} checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
