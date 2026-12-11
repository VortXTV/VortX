#!/usr/bin/env bash
# Refuses to let tooling references reach the public repository.
#
# WHY THIS EXISTS. References to development tooling do not belong in what this repository
# publishes. Earlier ones were caught by hand, one at a time, after the fact.
#
# Catching them by reading is not a control. This is the control.
#
# SCOPE, and why it is drawn here. Three things are checked because three things are published:
# tracked file CONTENT, the commit MESSAGES being pushed, and the REF NAMES being pushed. Author and
# committer identity are checked too on our own commits, since a stray local git config is the other
# way this leaks.
#
# WHOSE COMMITS. The naming rule covers our own commits. Commit metadata (message, author,
# committer, attribution trailers) is checked on every commit whose author OR committer email is
# listed in MAINTAINER_EMAILS below. The committer counts because a tool that sets its own author
# identity on our machine still commits as us: scoping by author alone let exactly that leak through,
# so this reads spec 5.10's "whose author is a maintainer" by its intent, our own commits. Outside
# contributors' commits, committed by them or by GitHub's web editor, are merged exactly as they were
# written, never stripped or refused, so their metadata is not checked here. A contributor commit we
# rebase, cherry-pick or amend carries us as committer and is checked; the landing flow uses merge
# commits and never rebases. The merge commit the owner makes carries a maintainer identity, so a
# pull request title that trips the pattern still fails, and the owner edits the merge message.
# Tracked paths and the content of every tracked file stay checked for everyone, whatever a committed
# .gitattributes or a NUL byte makes git classify the file as, and whatever the checkout writes to
# disk for it.
#
# USAGE
#   tooling-reference-guard.sh [<range>]         tracked content (each file on disk and its index
#                                                blob) and paths of the checkout, the commits in
#                                                <range> (default: upstream..HEAD) and the branch name
#   tooling-reference-guard.sh --content-at <rev>
#                                                tracked content and paths of <rev>'s tree only; no
#                                                commit metadata, no branch name, no checkout
# Exit 0 clean, 1 found, 2 usage or git error. An error never reads as clean.
#
# WHAT IS DELIBERATELY ALLOWED. The ignore rules and the Xcode exclude patterns must name what they
# exclude, and removing them would cause the leak rather than prevent it. They are allowlisted by
# exact path so the guard stays loud everywhere else.
set -uo pipefail

PATTERN='\bclaude\b|\bcodex\b|\banthropic\b|\bopenai\b|\bchatgpt\b|\bcopilot\b'
ALLOWED_PATHS='^(\.gitignore|app/project\.yml|scripts/tooling-reference-guard\.sh)$'
PATTERN_NOB='claude|codex|anthropic|openai|chatgpt|copilot'
# Commit-message exceptions, by FULL sha. These two commits predate this guard, are already public
# and are not rewritten. They are allowlisted so that re-scanning old history in a pushed range does
# not fail forever. This exempts ONLY these exact commits; every other message, identity, path and
# file stays checked. Add a new entry only for a commit that is already public and cannot be
# rewritten, with the reason.
ALLOWED_COMMITS='87d595545c43fbc615b0e0aa6a85c826899c8b60 72816ecd08380a8c78909c663d7d2235debe9add'
# Maintainer identities, matched against a commit's author email and its committer email, without
# regard to letter case (see WHOSE COMMITS above). An empty email is treated as a maintainer's, so
# such a commit is checked.
MAINTAINER_EMAILS='50227842+mamaclapper@users.noreply.github.com mamaclapper@users.noreply.github.com 41898282+github-actions[bot]@users.noreply.github.com'
FAIL=0
SKIPPED=0

say() { printf '%s\n' "$*" >&2; }
usage_error() {
    say "tooling-reference guard: $*"
    say "usage: tooling-reference-guard.sh [<range>] | --content-at <rev>"
    exit 2
}

# Arguments. CONTENT_AT is the tree OID to read in --content-at mode, empty otherwise.
CONTENT_AT=""
RANGE=""
case "${1:-}" in
    --content-at)
        [ "$#" -eq 2 ] && [ -n "$2" ] || usage_error "--content-at takes exactly one revision"
        CONTENT_AT="$(git rev-parse --verify --quiet "$2^{tree}")" \
            || usage_error "--content-at: '$2' does not name a tree in this repository"
        # Paths are reported from the top of the tree, wherever this was started.
        TOP="$(git rev-parse --show-toplevel 2>/dev/null)" && cd "$TOP" \
            || usage_error "--content-at: not inside a git work tree"
        ;;
    -*) usage_error "unknown option '$1'" ;;
    *) RANGE="${1:-}" ;;
esac

# is_maintainer EMAIL: true for a listed identity in any letter case, and for an empty email. No
# subprocess, because it runs once per commit in the range.
is_maintainer() {
    local found=1
    [ -z "$1" ] && return 0
    shopt -s nocasematch
    case " $MAINTAINER_EMAILS " in *" $1 "*) found=0 ;; esac
    shopt -u nocasematch
    return "$found"
}

# 1. Tracked file content. One `git grep` pass over the index, not a subprocess per file: the
#    per-file loop this replaced took over two minutes on this repo, and a guard nobody waits for is
#    a guard nobody runs.
# `git grep -E` does NOT support \b word boundaries; it silently matches nothing, which made the
# first version of this guard report clean against a deliberately planted violation. PCRE (-P) does
# support them, so the content scan uses -P and falls back to a boundary-free pattern if this git
# was built without PCRE. A guard that cannot fail its own negative test is worse than no guard.
if git grep -lIiP 'claude' -- . >/dev/null 2>&1 || [ $? -le 1 ]; then
    GREP_ARGS=(-P -e "$PATTERN")
else
    GREP_ARGS=(-E -e "$PATTERN_NOB")
fi
# Every file is searched as text (-a). This scan used -I, which skips whatever git classifies as
# binary, and whoever commits a file decides that: a committed .gitattributes `binary` or `-diff`
# entry, or one NUL byte, hid the whole file from this check. Attributes are also read from the empty
# tree where this git has --attr-source, so nothing committed in .gitattributes is consulted while
# scanning; a git without it runs the same -a scan, which does not ask attributes whether a file is
# binary.
SCAN_GIT=(git)
EMPTY_TREE="$(git hash-object -t tree /dev/null 2>/dev/null || true)"
if [ -n "$EMPTY_TREE" ] && git --attr-source="$EMPTY_TREE" check-attr diff -- probe >/dev/null 2>&1; then
    SCAN_GIT=(git --attr-source="$EMPTY_TREE")
fi
# Without --content-at every tracked file is read twice: as the checkout holds it on disk, and as its
# index blob, which is the content a commit publishes. The disk copy alone is not that content, and
# whoever commits decides how it differs: a committed .gitattributes `working-tree-encoding` entry
# makes the checkout write the file in another encoding than its blob, and on a case-folding
# filesystem two tracked paths that differ only in letter case check out to one file. Either way the
# disk copy can lack a word the blob carries, which hid the file from this mode in a fresh clone, the
# checkout the pushed-ref job scans. The disk pass stays, so a tracked file edited but not yet staged
# is still read.
# Files whose content matches, outside ALLOWED_PATHS. Reads the CONTENT_AT tree when set, else the
# checkout and the index. git grep exits 1 for no match; anything above that is an error, never a
# clean result.
rc=0
if [ -n "$CONTENT_AT" ]; then
    RAW="$("${SCAN_GIT[@]}" grep -lai "${GREP_ARGS[@]}" "$CONTENT_AT" -- 2>/dev/null)" || rc=$?
    RAW="$(printf '%s\n' "$RAW" | sed "s|^$CONTENT_AT:||")"
else
    RAW="$("${SCAN_GIT[@]}" grep -lai "${GREP_ARGS[@]}" -- . 2>/dev/null)" || rc=$?
    if [ "$rc" -le 1 ]; then
        rc=0
        RAW_INDEX="$("${SCAN_GIT[@]}" grep --cached -lai "${GREP_ARGS[@]}" -- . 2>/dev/null)" || rc=$?
        RAW="$(printf '%s\n%s\n' "$RAW" "$RAW_INDEX" | LC_ALL=C sort -u)"
    fi
fi
[ "$rc" -le 1 ] || { say "tooling-reference guard: git grep failed (exit $rc); refusing to report clean"; exit 2; }
HITS="$(printf '%s\n' "$RAW" | grep -v '^$' | grep -vE "$ALLOWED_PATHS" || true)"
if [ -n "$HITS" ]; then
    say "TOOLING REFERENCE in tracked files:"
    printf '%s\n' "$HITS" | sed 's/^/    /' >&2
    FAIL=1
fi

# 2. Tracked paths. A filename leaks as readily as its contents.
rc=0
if [ -n "$CONTENT_AT" ]; then
    RAW="$(git ls-tree -r --full-tree --name-only "$CONTENT_AT" 2>/dev/null)" || rc=$?
else
    RAW="$(git ls-files 2>/dev/null)" || rc=$?
fi
[ "$rc" -eq 0 ] || { say "tooling-reference guard: listing tracked paths failed (exit $rc); refusing to report clean"; exit 2; }
PATHHITS="$(printf '%s\n' "$RAW" | grep -iE "$PATTERN" || true)"
if [ -n "$PATHHITS" ]; then
    say "TOOLING REFERENCE in tracked paths:"
    printf '%s\n' "$PATHHITS" | sed 's/^/    /' >&2
    FAIL=1
fi

# 3. Commit messages and identities in the range being pushed. RANGE defaults to whatever is not yet
#    on origin, so a pre-push hook and a CI run both get the right answer without arguments.
#    --content-at reads a tree, not commits, so it has no range.
if [ -z "$RANGE" ] && [ -z "$CONTENT_AT" ]; then
    UPSTREAM="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
    [ -n "$UPSTREAM" ] && RANGE="$UPSTREAM..HEAD"
fi
if [ -n "$RANGE" ]; then
    # One listing for the whole range: sha, author email and committer email, split on the unit
    # separator so an empty email stays an empty field. An unusable range is an error, never clean.
    rc=0
    COMMITS="$(git log --format='%H%x1f%ae%x1f%ce' "$RANGE" -- 2>/dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || { say "tooling-reference guard: range '$RANGE' is not usable (git log exit $rc); refusing to report clean"; exit 2; }
    while IFS=$'\x1f' read -r h author_email committer_email; do
        [ -z "$h" ] && continue
        # already-public, un-rewritable commits (see ALLOWED_COMMITS above)
        case " $ALLOWED_COMMITS " in *" $h "*) continue ;; esac
        # contributor commits keep their metadata as written (see WHOSE COMMITS above)
        if ! is_maintainer "$author_email" && ! is_maintainer "$committer_email"; then
            SKIPPED=$((SKIPPED + 1))
            continue
        fi
        if git log -1 --format='%B%n%an%n%ae%n%cn%n%ce' "$h" 2>/dev/null | grep -qiE "$PATTERN"; then
            say "TOOLING REFERENCE in commit: $(git log -1 --format='%h %s' "$h" 2>/dev/null)"
            FAIL=1
        fi
        # Attribution trailers are banned, with ONE exception: GitHub's own dependabot bot adds a
        # `Co-authored-by: dependabot[bot]` line to every squash-merged dependency PR. That is a
        # public GitHub dependency bot, not an authorship or tooling-attribution leak, and refusing
        # it would break every routine dependabot merge (it did, on the actions/checkout bump). Every
        # other co-authored-by, and any "generated with", is still refused.
        # Capture the offending lines rather than piping into `grep -q`: BSD `grep -q` combined with
        # `-v` misreports its exit status through a pipe, which would make this pass on a real trailer.
        ATTR="$(git log -1 --format='%B' "$h" 2>/dev/null \
                  | grep -iE '^co-authored-by|generated with' \
                  | grep -ivE '^co-authored-by:[[:space:]]*dependabot\[bot\]' || true)"
        if [ -n "$ATTR" ]; then
            say "ATTRIBUTION TRAILER in commit: $(git log -1 --format='%h %s' "$h" 2>/dev/null)"
            FAIL=1
        fi
    done <<<"$COMMITS"
fi

# 4. The ref name itself. --content-at reads a tree, not the checkout, so it has no branch name.
if [ -z "$CONTENT_AT" ]; then
    CURRENT="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo '')"
    if printf '%s' "$CURRENT" | grep -qiE "$PATTERN"; then
        say "TOOLING REFERENCE in the branch name: $CURRENT"
        FAIL=1
    fi
fi

if [ "$SKIPPED" -gt 0 ]; then
    echo "commit metadata: $SKIPPED contributor commit(s) left as written; tracked paths and file content are still checked"
fi

if [ "$FAIL" -ne 0 ]; then
    say ""
    say "Refusing to publish. Fix the references above, or add a deliberate exception to"
    say "ALLOWED_PATHS in scripts/tooling-reference-guard.sh with a comment saying why."
    exit 1
fi
echo "tooling-reference guard: clean"
