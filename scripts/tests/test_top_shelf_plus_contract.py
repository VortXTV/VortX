"""Source contracts for the Top Shelf spotlight: text checks on the sources, not rendered UI or device evidence.

Run with `python3 scripts/tests/test_top_shelf_plus_contract.py`. It needs nothing but Python, stops at the
first failed check with a non-zero exit status and prints how many checks passed.

Each contract is a function that takes source text and raises ValueError when the text breaks the rule. It is
checked on the real sources and on broken copies of them that it must refuse, so a rule that has stopped
checking anything fails here instead of passing quietly. To add a contract, write the function and register
one `@check` for the real sources and one for each broken copy.
"""
from pathlib import Path
from typing import Callable, List, Tuple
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
OPEN_LOG = 'DiagnosticsLog.log("deeplink", "open detail type=\\(type)")'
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
    rejects(log_contract, changed(read(ROUTER), OPEN_LOG, OPEN_LOG.replace('")', ' id=\\(id)")')))


@check("a deeplink log line that reaches the id through a member or by concatenation is refused")
def _() -> None:
    rejects(log_contract, changed(read(ROUTER), OPEN_LOG, OPEN_LOG.replace('")', ' \\(link.id)")')))
    rejects(log_contract, changed(read(ROUTER), OPEN_LOG, OPEN_LOG.replace('")', ' " + id)')))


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
    signature = PRESENTATION + " result: ReadResult) -> Presentation {\n"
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
                      "readResult", "writeResult")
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
NEVER_SET = ("previewVideoURL", "cinemagraphURL", "mediaOptions", "namedAttributes", "duration", "creationDate",
             "expirationDate")
NEVER_USED = ("URLSession", "UserDefaults")
CAROUSEL = re.compile(r"TVTopShelfCarouselContent\(")
DETAILS = re.compile(r"TVTopShelfCarouselContent\(\s*style:\s*\.details\s*,\s*items:")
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
LOAD_RENDER = "let rendered = render(TopShelfSnapshot.presentation(for: result))\n"
LOAD_END = "        completionHandler(rendered.content)\n"
SLOT_GENRE = "        shelf.genre = item.genre\n"
SLOT_DISPLAY = "        shelf.displayAction = open\n"
SLOT_RESUME = "            shelf.playAction = open\n"
SLOT_TRAILER = ("            shelf.playAction = TopShelfSnapshot.trailerURL(type: item.type, id: item.id)"
                ".map(TVTopShelfAction.init)\n")
SLOT_IMAGE = "if let wide = item.wide, let url = URL(string: wide) {\n"
POSTER_PLAY = "        shelf.playAction = open      // play/pause pressed while focused\n"
STYLE = "TVTopShelfCarouselContent(style: .details,"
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
    """A spotlight is the details carousel over still art, and rows are sectioned content.

    Nothing that plays or claims a fact the shelf cannot vouch for is set: no video, media option, named
    attribute, duration or date. The provider reads no preference and opens no connection. A spotlight item
    shows the wide image and never the poster, and a poster in rows never the wide image.
    """
    code = scan(provider, keep_literals=False)
    for name in NEVER_SET + NEVER_USED:
        if mentions(code, name):
            raise ValueError(f"the provider uses {name}")
    if len(CAROUSEL.findall(code)) != 1 or len(DETAILS.findall(code)) != 1:
        raise ValueError("the provider does not build exactly one carousel, in the details style")
    if len(SECTIONED.findall(code)) != 1:
        raise ValueError("the provider does not build exactly one sectioned content")
    slot = block(code, CAROUSEL_ITEM)
    poster = block(code, SECTIONED_ITEM)
    if not mentions(slot, "setImageURL") or not mentions(slot, "wide") or mentions(slot, "poster"):
        raise ValueError("a spotlight item does not take its image from the wide file alone")
    if not mentions(poster, "setImageURL") or not mentions(poster, "poster") or mentions(poster, "wide"):
        raise ValueError("a poster in rows does not take its image from the poster alone")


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


@check("the provider sets no video, media option, named attribute, duration or date and uses the details style")
def _() -> None:
    rendering_contract(read(PROVIDER))


@check("a provider that sets a preview, a media option, a duration or a date is refused")
def _() -> None:
    provider = read(PROVIDER)
    values = {"previewVideoURL": "nil", "cinemagraphURL": "nil", "mediaOptions": "[.videoResolutionHD]",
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


@check("a carousel in the actions style, or a second carousel, is refused")
def _() -> None:
    provider = read(PROVIDER)
    rejects(rendering_contract, changed(provider, STYLE, STYLE.replace(".details", ".actions")))
    second = "        _ = TVTopShelfCarouselContent(style: .actions, items: [])\n"
    rejects(rendering_contract, changed(provider, LOAD_START, LOAD_START + second))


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


# The wide-art fetcher: one session, one temporary file, nothing else

FETCHER = ROOT / "app/SourcesTV/TopShelfWideArtFetcher.swift"
FETCHER_SOURCE = "app/SourcesTV/TopShelfWideArtFetcher.swift"
FETCHER_TEST = "app/Tests/TopShelfWideArtFetcherTests.swift"
FETCHER_SLICE = ("app/SourcesShared/TopShelfSnapshot.swift", PLAN_SOURCE, "app/SourcesShared/TraktArtworkPolicy.swift",
                 FETCHER_SOURCE)
FETCHER_IMPORTS = ("Foundation", "ImageIO", "CoreGraphics")
FETCHER_NEVER = ("MainActor", "DispatchQueue", "OperationQueue", "Thread", "NotificationCenter", "detached",
                 "UserDefaults", "Bundle", "ProcessInfo", "containerURL", "appGroupID", "appGroupSource", "FileManager",
                 "removeItem", "moveItem", "copyItem", "replaceItemAt", "rename", "unlink", "createDirectory",
                 "commitWideArtwork", "pruneWideArtwork", "clearWideArtworkCache", "storeArtwork", "writeResult",
                 "TopShelfSnapshotWriter")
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
FETCH = "    static func fetch(_ address: String, to temporary: URL) async -> TopShelfPlan.WideFetchEnd {\n"
FETCH_WRITE = "            try jpeg.write(to: temporary, options: .atomic)\n"
FETCH_REQUEST = "            let (bytes, response) = try await session.bytes(for: request)\n"
HOP_SECURE = "guard let url = request.url, TopShelfWideArtFetcher.isSecure(url),\n"
HOP_BUDGET = "redirects.admit(taskID: task.taskIdentifier) else {\n"
HOP_FINISH = "            redirects.finish(taskID: task.taskIdentifier)\n"


def fetcher_contract(fetcher: str) -> None:
    """The fetcher downloads through its one session and writes the one temporary file it is given.

    It runs wherever its caller runs, never on the main actor by its own choice, starts no task and keeps no
    variable, so a pass can cancel it and two passes cannot share state through it. It reads no preference and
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
    if [m.group(1) for m in REQUEST_CALL.finditer(code)] != ["session"]:
        raise ValueError("the fetcher does not make exactly one request, through its own session")
    if [m.group(1) for m in WRITE_CALL.finditer(code)] != ["temporary"]:
        raise ValueError("the fetcher writes something other than the one temporary file it is given")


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
