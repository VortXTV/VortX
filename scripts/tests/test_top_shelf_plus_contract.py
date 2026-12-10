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
