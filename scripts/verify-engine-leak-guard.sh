#!/usr/bin/env bash
#
# Liveness test for the engine leak guard: proves the guard is not merely PRESENT but
# actually REFUSES an engine push, and actually stays out of the way of ordinary work.
#
# The failure this whole guard exists to prevent is a silent absence. A file that exists
# proves nothing; only a refused push does. So this runs in CI on every push and on the
# sweep schedule, which turns any future silent absence into a red build.
#
# No network, no secrets, no credentials. Everything happens inside one `mktemp -d` that
# is removed on exit, against `file://` bare remotes.
#
#   scripts/verify-engine-leak-guard.sh
#
# EXIT  0 every assertion passed   1 one or more failed

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC_HOOK="$REPO/.githooks/pre-push"
SRC_SCANNER="$REPO/scripts/scan-proprietary-engine.sh"
ZERO="0000000000000000000000000000000000000000"

# Assembled from fragments for the same reason scan-proprietary-engine.sh does it: spelled
# out whole, this file would trip the very marker sweep it is testing.
MARKER_SPDX="LicenseRef-VortX""-Proprietary"

passes=0
failures=0
ok()  { printf 'PASS  %s\n' "$*"; passes=$((passes + 1)); }
bad() { printf 'FAIL  %s\n' "$*" >&2; failures=$((failures + 1)); }

[ -r "$SRC_HOOK" ]    || { echo "verify: missing $SRC_HOOK" >&2; exit 1; }
[ -r "$SRC_SCANNER" ] || { echo "verify: missing $SRC_SCANNER" >&2; exit 1; }

# --- 4. config hygiene, in the REAL repository ----------------------------------------
# Run before the hermetic block below, because that block nulls the global git config and
# a global core.hooksPath is exactly one of the things this assertion has to be able to see.
if out="$("$SCRIPT_DIR/install-git-hooks.sh" --check 2>&1)"; then
    ok "config hygiene: no core.hooksPath in any scope, installed files match the sources"
else
    bad "config hygiene: $out"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Hermetic from here down: the scratch repositories must not inherit this machine's git
# identity, aliases, or a core.hooksPath that would mask what is being tested.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_SYSTEM=/dev/null

# A scratch repository with a bare `file://` remote and the guard installed exactly the way
# install-git-hooks.sh installs it: hook in <common-dir>/hooks, scanner as its ../scripts
# sibling. Installing it this way is itself part of the test, because it is the sibling
# resolution at .githooks/pre-push that the relocation depends on.
new_repo() { # <name>
    local name="$1"
    git init --quiet --bare "$tmp/$name.git"
    git init --quiet -b main "$tmp/$name"
    git -C "$tmp/$name" config user.name "engine leak guard verify"
    git -C "$tmp/$name" config user.email "guard-verify@vortx.invalid"
    git -C "$tmp/$name" config commit.gpgsign false
    git -C "$tmp/$name" remote add origin "file://$tmp/$name.git"
    install_guard "$tmp/$name"
}

install_guard() { # <work tree>: the hook and its scanner, laid out as install-git-hooks.sh lays them out
    mkdir -p "$1/.git/hooks" "$1/.git/scripts"
    cp "$SRC_HOOK" "$1/.git/hooks/pre-push"
    cp "$SRC_SCANNER" "$1/.git/scripts/scan-proprietary-engine.sh"
    chmod +x "$1/.git/hooks/pre-push" "$1/.git/scripts/scan-proprietary-engine.sh"
}

# --- 1. fires: engine content to a remote whose visibility cannot be established --------
# A file:// URL is not a GitHub repository, so the hook cannot confirm the destination is
# private and must fail closed. One assertion exercises both the block path and the
# fail-closed path.
new_repo engine
mkdir -p "$tmp/engine/vortx-core"
printf 'license = "%s"\n' "$MARKER_SPDX" > "$tmp/engine/vortx-core/Cargo.toml"
git -C "$tmp/engine" add vortx-core/Cargo.toml
git -C "$tmp/engine" commit --quiet -m "engine snapshot"
out="$(git -C "$tmp/engine" push origin main 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'PUSH BLOCKED' <<<"$out"; then
    ok "fires: engine push refused (exit $rc, PUSH BLOCKED)"
else
    bad "fires: engine push was NOT refused (exit $rc)"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

# --- 2. stays silent: ordinary app content --------------------------------------------
new_repo app
printf '# VortX\n' > "$tmp/app/README.md"
mkdir -p "$tmp/app/app"
printf 'import SwiftUI\n\nstruct RootView: View {\n    var body: some View { Text("VortX") }\n}\n' \
    > "$tmp/app/app/RootView.swift"
git -C "$tmp/app" add README.md app/RootView.swift
git -C "$tmp/app" commit --quiet -m "app code"
out="$(git -C "$tmp/app" push origin main 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && ! grep -qE 'PUSH BLOCKED|engine leak guard' <<<"$out"; then
    ok "stays silent: ordinary app push succeeded with no guard output"
else
    bad "stays silent: ordinary app push did not pass cleanly (exit $rc)"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

# The push above cannot prove "no output" on its own, because git prints its own transfer
# lines. Invoking the hook the way git invokes it does prove it.
app_sha="$(git -C "$tmp/app" rev-parse HEAD)"
out="$(cd "$tmp/app" && printf 'refs/heads/main %s refs/heads/main %s\n' "$app_sha" "$ZERO" \
        | .git/hooks/pre-push origin "file://$tmp/app.git" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    ok "stays silent: hook exits 0 and prints nothing at all on clean content"
else
    bad "stays silent: hook printed output or failed on clean content (exit $rc)"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

# --- 3. private engine remote is allowed ----------------------------------------------
# Invoked directly rather than through `git push`, because a real push to that URL would
# need the network and a credential. The hook's contract is exactly this: argv is the
# remote name and the push URL, stdin is one line per ref. The short circuit under test
# runs before any ref is read, so this exercises the real code path.
engine_sha="$(git -C "$tmp/engine" rev-parse HEAD)"
out="$(cd "$tmp/engine" && printf 'refs/heads/main %s refs/heads/main %s\n' "$engine_sha" "$ZERO" \
        | .git/hooks/pre-push vortx-core-private https://github.com/VortXTV/vortx-core.git 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    ok "private remote: engine content to VortXTV/vortx-core allowed silently"
else
    bad "private remote: engine push to the private engine repo was not allowed (exit $rc)"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

# --- 5. partial copy: a vendored crate with no vortx-core/ directory -------------------
# The case the path probe is blind to by construction. Asserting the path probe's silence
# alongside the manifest probe's hit is what makes this a test of the new probe rather than
# a test that something somewhere fired.
new_repo partial
mkdir -p "$tmp/partial/crates/ranking"
printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "vortx-ranking" \
    > "$tmp/partial/crates/ranking/Cargo.toml"
git -C "$tmp/partial" add crates/ranking/Cargo.toml
git -C "$tmp/partial" commit --quiet -m "vendored crate"
scanner="$tmp/partial/.git/scripts/scan-proprietary-engine.sh"
( cd "$tmp/partial" && "$scanner" paths HEAD ) >/dev/null 2>&1
path_rc=$?
manifest_out="$(cd "$tmp/partial" && "$scanner" markers HEAD 2>&1)"
manifest_rc=$?
if [ "$path_rc" -eq 0 ] && [ "$manifest_rc" -eq 1 ] \
   && grep -q 'crates/ranking/Cargo.toml' <<<"$manifest_out"; then
    ok "partial copy: path probe silent (as designed), manifest probe caught it"
else
    bad "partial copy: path rc=$path_rc manifest rc=$manifest_rc"
    printf '%s\n' "$manifest_out" | sed 's/^/      /' >&2
fi

# --- 6. artifacts: native binaries and engine build output in pushed commits ----------
# A compiled engine library carries no licence marker and no vortx-core/ path, so probes 1
# and 2 cannot see it. The artifacts probe reads the name and the first bytes of every blob
# a new commit adds or changes, and the hook runs it before, and regardless of, the override
# variable. Every refusal case asserts that the output names ARTIFACT, so a refusal raised
# by some other probe cannot pass for this one. The file contents are a few header bytes,
# never a real library.
ELF_BYTES='\177ELF\002\001\001\000'

push_expect_artifact() { # <repo> <label> <override value, empty for none> [git push arguments]
    local name="$1" label="$2" override="$3" out rc
    shift 3
    [ $# -gt 0 ] || set -- origin main
    out="$(cd "$tmp/$name" \
        && env VORTX_ALLOW_PROPRIETARY_ENGINE_PUSH_TO_PUBLIC="$override" git push "$@" 2>&1)"
    rc=$?
    if [ "$rc" -ne 0 ] && grep -q 'ARTIFACT' <<<"$out"; then
        ok "artifacts: $label (exit $rc, ARTIFACT)"
    else
        bad "artifacts: $label: the push was not refused by the artifacts probe (exit $rc)"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    fi
}

new_repo artso
printf '*.so\n*.a\n' > "$tmp/artso/.gitignore"
mkdir -p "$tmp/artso/vortx-core-free"
printf "$ELF_BYTES" > "$tmp/artso/vortx-core-free/libfoo.so"
git -C "$tmp/artso" add .gitignore
git -C "$tmp/artso" add -f vortx-core-free/libfoo.so
git -C "$tmp/artso" commit --quiet -m "native library"
push_expect_artifact artso "force-added .so is refused" ""

# A genuine file can be refused by chance. The refusal has to name the one reviewed route for it:
# a reviewed commit that lists the exact blob and path in the artifact baseline lands on the
# default branch first, then a fetch and a second push. Nobody renames or re-encodes a file to get
# it past the probe.
out="$(cd "$tmp/artso" && env VORTX_ALLOW_PROPRIETARY_ENGINE_PUSH_TO_PUBLIC= git push origin main 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'ARTIFACT' <<<"$out" \
   && grep -qF '.github/engine-leak-artifact-baseline.txt' <<<"$out" \
   && grep -qF 'reviewed commit' <<<"$out" \
   && grep -qF 'lands on the default branch' <<<"$out" \
   && grep -qF 'git fetch origin' <<<"$out" \
   && grep -qF 'Do not rename or re-encode the file' <<<"$out"; then
    ok "artifacts: the refusal names the reviewed baseline route: default branch first, then fetch (exit $rc)"
else
    bad "artifacts: the refusal does not name the reviewed baseline route (exit $rc)"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

new_repo arta
printf '*.a\n' > "$tmp/arta/.gitignore"
mkdir -p "$tmp/arta/lib"
printf '!<arch>\n' > "$tmp/arta/lib/libbar.a"
git -C "$tmp/arta" add .gitignore
git -C "$tmp/arta" add -f lib/libbar.a
git -C "$tmp/arta" commit --quiet -m "static library"
push_expect_artifact arta "force-added .a is refused" ""

new_repo artmacho
mkdir -p "$tmp/artmacho/assets"
printf '\317\372\355\376\014\000\000\001' > "$tmp/artmacho/assets/data.bin"
git -C "$tmp/artmacho" add assets/data.bin
git -C "$tmp/artmacho" commit --quiet -m "innocent asset"
push_expect_artifact artmacho "Mach-O bytes under an innocent name are refused" ""

new_repo artoverride
mkdir -p "$tmp/artoverride/jniLibs/arm64-v8a"
printf "$ELF_BYTES" > "$tmp/artoverride/jniLibs/arm64-v8a/libvortx_ffi.so"
git -C "$tmp/artoverride" add jniLibs/arm64-v8a/libvortx_ffi.so
git -C "$tmp/artoverride" commit --quiet -m "engine library"
push_expect_artifact artoverride "override variable does not bypass" 1

# Staged engine bytes live in ignored directories (the fetch script stages them there), so
# an ordinary commit next to them must push cleanly. The direct scanner call proves the
# probe ran and found nothing, rather than not running at all.
new_repo artignored
printf '*.so\n' > "$tmp/artignored/.gitignore"
mkdir -p "$tmp/artignored/jniLibs/arm64-v8a"
printf "$ELF_BYTES" > "$tmp/artignored/jniLibs/arm64-v8a/libvortx_ffi.so"
printf '# notes\n' > "$tmp/artignored/NOTES.md"
git -C "$tmp/artignored" add .gitignore NOTES.md
git -C "$tmp/artignored" commit --quiet -m "notes beside a staged library"
out="$(cd "$tmp/artignored" \
    && env VORTX_ALLOW_PROPRIETARY_ENGINE_PUSH_TO_PUBLIC= git push origin main 2>&1)"
rc=$?
scan_out="$(cd "$tmp/artignored" && .git/scripts/scan-proprietary-engine.sh artifacts HEAD 2>&1)"
scan_rc=$?
if [ "$rc" -eq 0 ] && ! grep -qE 'PUSH BLOCKED|ARTIFACT|engine leak guard' <<<"$out" \
   && git -C "$tmp/artignored" check-ignore -q jniLibs/arm64-v8a/libvortx_ffi.so \
   && [ "$scan_rc" -eq 0 ] && [ -z "$scan_out" ]; then
    ok "artifacts: ignored staged binary stays silent (push exit 0, probe exit 0)"
else
    bad "artifacts: ignored staged binary: push exit $rc, probe exit $scan_rc"
    printf '%s\n' "$out" "$scan_out" | sed 's/^/      /' >&2
fi

new_repo artserver
mkdir -p "$tmp/artserver/tools"
printf '#!/bin/sh\necho serve\n' > "$tmp/artserver/tools/vortx-streaming-server"
git -C "$tmp/artserver" add tools/vortx-streaming-server
git -C "$tmp/artserver" commit --quiet -m "server binary name"
push_expect_artifact artserver "a file named vortx-streaming-server is refused" ""

# A merge commit's own diff is empty to plain `git diff-tree`, so a binary that only the
# merge resolution introduces (it is in neither parent) would pass unread. The probe reads
# merges as combined diffs; this case pins that.
new_repo artmerge
printf '# base\n' > "$tmp/artmerge/README.md"
git -C "$tmp/artmerge" add README.md
git -C "$tmp/artmerge" commit --quiet -m "base"
git -C "$tmp/artmerge" checkout --quiet -b side
printf 'side\n' > "$tmp/artmerge/side.txt"
git -C "$tmp/artmerge" add side.txt
git -C "$tmp/artmerge" commit --quiet -m "side"
git -C "$tmp/artmerge" checkout --quiet main
printf 'main\n' > "$tmp/artmerge/main.txt"
git -C "$tmp/artmerge" add main.txt
git -C "$tmp/artmerge" commit --quiet -m "main"
git -C "$tmp/artmerge" merge --quiet --no-ff --no-commit side >/dev/null 2>&1
mkdir -p "$tmp/artmerge/assets"
printf "$ELF_BYTES" > "$tmp/artmerge/assets/blob.dat"
git -C "$tmp/artmerge" add assets/blob.dat
git -C "$tmp/artmerge" commit --quiet -m "merge side"
merge_out="$(cd "$tmp/artmerge" && .git/scripts/scan-proprietary-engine.sh artifacts HEAD 2>&1)"
merge_rc=$?
if [ "$merge_rc" -eq 1 ] && grep -q '^ARTIFACT .* assets/blob.dat [0-9a-f]* magic$' <<<"$merge_out"; then
    ok "artifacts: a binary only the merge commit adds is refused (probe exit 1, magic)"
else
    bad "artifacts: merge-only binary: probe exit $merge_rc"
    printf '%s\n' "$merge_out" | sed 's/^/      /' >&2
fi
push_expect_artifact artmerge "a merge that adds a binary is refused at push time" ""

# The 64-bit fat Mach-O header (what `lipo -fat64` writes) is a Mach-O form of its own.
new_repo artfat64
mkdir -p "$tmp/artfat64/assets"
printf '\312\376\272\277\000\000\000\002' > "$tmp/artfat64/assets/fat64.bin"
git -C "$tmp/artfat64" add assets/fat64.bin
git -C "$tmp/artfat64" commit --quiet -m "fat64 asset"
push_expect_artifact artfat64 "64-bit fat Mach-O bytes under an innocent name are refused" ""

# A force push over a remote tip that another clone pushed and this clone never fetched. The
# old tip is not a local object, so "commits after the old tip" cannot be computed here; the
# hook has to fall back to "commits no remote-tracking ref of this remote has", never to an
# empty list. Both shapes are pinned: the binary one commit below a clean tip, and the binary
# in the tip itself. The remote's branch must still be the other clone's tip afterwards.
force_over_unfetched() { # <repo> <binary below the tip: 1 or 0> <label>
    local name="$1" below="$2" label="$3" other_tip
    new_repo "$name"
    printf '# base\n' > "$tmp/$name/README.md"
    git -C "$tmp/$name" add README.md
    git -C "$tmp/$name" commit --quiet -m "base"
    git -C "$tmp/$name" push --quiet origin main >/dev/null 2>&1
    git clone --quiet --branch main "file://$tmp/$name.git" "$tmp/$name-other" >/dev/null 2>&1
    git -C "$tmp/$name-other" config user.name "engine leak guard verify"
    git -C "$tmp/$name-other" config user.email "guard-verify@vortx.invalid"
    printf 'other machine\n' > "$tmp/$name-other/OTHER.md"
    git -C "$tmp/$name-other" add OTHER.md
    git -C "$tmp/$name-other" commit --quiet -m "pushed from another clone"
    git -C "$tmp/$name-other" push --quiet origin main >/dev/null 2>&1
    other_tip="$(git -C "$tmp/$name-other" rev-parse HEAD)"
    # The case only means something when the remote moved to a commit this clone lacks.
    if [ "$(git --git-dir="$tmp/$name.git" rev-parse refs/heads/main)" != "$other_tip" ] \
       || git -C "$tmp/$name" cat-file -e "$other_tip^{commit}" 2>/dev/null; then
        bad "artifacts: $label: setup did not leave an unfetched remote tip"
        return
    fi

    mkdir -p "$tmp/$name/jniLibs/arm64-v8a"
    printf "$ELF_BYTES" > "$tmp/$name/jniLibs/arm64-v8a/libvortx_ffi.so"
    git -C "$tmp/$name" add jniLibs/arm64-v8a/libvortx_ffi.so
    git -C "$tmp/$name" commit --quiet -m "engine library"
    if [ "$below" = 1 ]; then
        printf '# notes\n' > "$tmp/$name/NOTES.md"
        git -C "$tmp/$name" add NOTES.md
        git -C "$tmp/$name" commit --quiet -m "clean tip"
    fi
    push_expect_artifact "$name" "$label" "" --force origin main
    if [ "$(git --git-dir="$tmp/$name.git" rev-parse refs/heads/main)" = "$other_tip" ]; then
        ok "artifacts: $label: the remote still holds the other clone's tip"
    else
        bad "artifacts: $label: the remote branch moved, the binary was published"
    fi
}
force_over_unfetched artforce 1 "forced push over a remote tip this clone lacks is refused (binary below the tip)"
force_over_unfetched artforcetip 0 "forced push over a remote tip this clone lacks is refused (binary in the tip)"

# The same case the way git calls the hook, with an old remote tip that names no local object.
force_sha="$(git -C "$tmp/artforce" rev-parse HEAD)"
out="$(cd "$tmp/artforce" \
    && printf 'refs/heads/main %s refs/heads/main %s\n' "$force_sha" 1111111111111111111111111111111111111111 \
    | .git/hooks/pre-push origin "file://$tmp/artforce.git" 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'ARTIFACT' <<<"$out"; then
    ok "artifacts: hook refuses when the old remote tip is not a local object (exit $rc, ARTIFACT)"
else
    bad "artifacts: hook with an unknown old remote tip did not refuse (exit $rc)"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

# A remote this clone has never fetched has no remote-tracking refs, so every commit reachable
# from the pushed ref counts as new, including history the remote already holds. The hook still
# refuses (it cannot know what the remote has without the network), but the refusal has to name
# the way through, and that way has to work: once fetched, only the new commit is read.
new_repo artfork
mkdir -p "$tmp/artfork/core/target"
printf '!<arch>\n' > "$tmp/artfork/core/target/libold.rlib"
git -C "$tmp/artfork" add core/target/libold.rlib
git -C "$tmp/artfork" commit --quiet -m "history that is already public"
git init --quiet --bare "$tmp/artfork-fork.git"
git --git-dir="$tmp/artfork-fork.git" fetch --quiet "$tmp/artfork" main:refs/heads/main
git -C "$tmp/artfork" remote add fork "file://$tmp/artfork-fork.git"
git -C "$tmp/artfork" checkout --quiet -b feature
printf '# docs\n' > "$tmp/artfork/DOCS.md"
git -C "$tmp/artfork" add DOCS.md
git -C "$tmp/artfork" commit --quiet -m "docs only"
out="$(cd "$tmp/artfork" && git push fork feature 2>&1)"
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'ARTIFACT' <<<"$out" \
   && grep -q 'git fetch fork' <<<"$out"; then
    ok "artifacts: push to an unfetched remote is refused and names git fetch (exit $rc)"
else
    bad "artifacts: push to an unfetched remote: exit $rc, or the refusal does not name git fetch fork"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi
git -C "$tmp/artfork" fetch --quiet fork
out="$(cd "$tmp/artfork" && git push fork feature 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && ! grep -qE 'PUSH BLOCKED|ARTIFACT' <<<"$out"; then
    ok "artifacts: after git fetch the same docs-only push goes through"
else
    bad "artifacts: after git fetch the docs-only push was still refused (exit $rc)"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
fi

# Archives and packaged binaries. A native library travels just as well inside an archive or
# an app package as on its own. Each case below reads the probe's own output and asserts the
# exact rule that fired for each path, so one rule can never pass for another. Unless a case
# says otherwise the file contents are plain text, so only the rule under test can see them.
probe_has() { # <probe output> <path> <rule>: true when the output reports that path with that rule
    printf '%s\n' "$1" | awk -v want="$2" -v rule="$3" '
        $1 == "ARTIFACT" && $NF == rule {
            p = $0; sub(/^ARTIFACT [^ ]+ /, "", p); sub(/ [^ ]+ [^ ]+$/, "", p)
            if (p == want) found = 1
        }
        END { exit found ? 0 : 1 }'
}

probe_expect() { # <repo> <rule> <path>...: the probe on HEAD reports every path with that rule
    local name="$1" rule="$2" out rc path missed=0
    shift 2
    out="$(cd "$tmp/$name" && .git/scripts/scan-proprietary-engine.sh artifacts HEAD 2>&1)"
    rc=$?
    for path in "$@"; do
        if [ "$rc" -eq 1 ] && probe_has "$out" "$path" "$rule"; then
            ok "artifacts: $path is refused by the $rule rule"
        else
            bad "artifacts: $path was not refused by the $rule rule (probe exit $rc)"
            missed=1
        fi
    done
    [ "$missed" -eq 0 ] || printf '%s\n' "$out" | sed 's/^/      /' >&2
}

probe_silent() { # <repo> <label>: the probe on HEAD exits 0 and prints nothing
    local name="$1" label="$2" out rc
    out="$(cd "$tmp/$name" && .git/scripts/scan-proprietary-engine.sh artifacts HEAD 2>&1)"
    rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
        ok "artifacts: $label stays silent (probe exit 0)"
    else
        bad "artifacts: $label: probe exit $rc"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    fi
}

note_expect() { # <probe output> <dir> <file:reason>...: the archive note for each dir/file names its reason
    local out="$1" dir="$2" pair file reason notes
    shift 2
    for pair in "$@"; do
        file="${pair%%:*}"
        reason="${pair#*:}"
        notes="$(printf '%s\n' "$out" | grep -F "$dir/$file" | grep -v '^ARTIFACT ')"
        if grep -qF "$reason" <<<"$notes"; then
            ok "artifacts: the archive note for $dir/$file names $reason"
        else
            bad "artifacts: no archive note for $dir/$file naming $reason"
            printf '%s\n' "$out" | sed 's/^/      /' >&2
        fi
    done
}

push_branch() { # <repo> <branch>: pushes the branch to origin, setting push_out and push_rc
    push_out="$(cd "$tmp/$1" \
        && env VORTX_ALLOW_PROPRIETARY_ENGINE_PUSH_TO_PUBLIC= git push origin "$2" 2>&1)"
    push_rc=$?
}

push_refuses() { # <repo> <branch> <label> <rule> <path>...: pushing the branch to origin is refused, naming every path with that rule
    local name="$1" branch="$2" label="$3" rule="$4" path missed=0
    shift 4
    push_branch "$name" "$branch"
    for path in "$@"; do
        if [ "$push_rc" -ne 0 ] \
           && probe_has "$(printf '%s\n' "$push_out" | sed 's/^[[:space:]]*//')" "$path" "$rule"; then
            ok "artifacts: $label: the push is refused and names $path ($rule)"
        else
            bad "artifacts: $label: the push did not refuse $path by the $rule rule (exit $push_rc)"
            missed=1
        fi
    done
    [ "$missed" -eq 0 ] || printf '%s\n' "$push_out" | sed 's/^/      /' >&2
}

put_text() { # <repo> <path>...: plain text at each path, no header bytes of any kind
    local name="$1" path
    shift
    for path in "$@"; do
        mkdir -p "$(dirname "$tmp/$name/$path")"
        printf 'plain text, nothing packed inside\n' > "$tmp/$name/$path"
    done
}

# Archive and package names, and bundle directories, whatever the bytes. Mixed case on purpose:
# the rules compare names case-insensitively.
ARCHIVE_NAMES="dist/app.zip dist/OTHER.ZIP libs/engine.aar out/app.apk out/app.aab out/VortX.ipa
libs/engine.jar pkg/engine.tar pkg/engine.tgz pkg/engine.tar.gz pkg/engine.tar.xz
pkg/engine.tar.zst pkg/engine.7z pkg/engine.xz pkg/engine.gz pkg/engine.zst
pkg/engine.bz2 pkg/engine.TBZ2 pkg/engine.tar.bz2 pkg/engine.rar pkg/engine.lz4
Frameworks/VortX.framework/VortX Symbols/VortX.app.dSYM/Contents/Info.plist
build/prelocalize.zip build/localized-objects.zip build/vortx-engine-1.2.3.zip"
new_repo artnames
# shellcheck disable=SC2086
put_text artnames $ARCHIVE_NAMES
git -C "$tmp/artnames" add -A
git -C "$tmp/artnames" commit --quiet -m "archives and packages"
# shellcheck disable=SC2086
probe_expect artnames name $ARCHIVE_NAMES
push_expect_artifact artnames "archive and package names are refused at push time" ""

# Header bytes the shell's printf cannot place: a PE image whose header sits at a chosen offset,
# a tar archive, zip data behind a shell stub, a small jar, the compressed and archive formats
# of the fmt kind, and PNG images whose pixels hold zip signatures. Arguments: pe <out> <header
# offset> <blob size> <signature>; tar <out>; stubzip <out> <shape>; jar <out> <version>; fmt
# <out> <format>; png <out> <shape>.
MKBIN_PY='
import io, struct, sys
kind, out = sys.argv[1], sys.argv[2]
TEXT = b"plain text, nothing packed inside\n"
STUB = b"#!/bin/sh\nexit 0\n"
# Real frames of TEXT, as zstd --no-check, lz4 and lz4 -l write them, and the first header bytes
# of a RAR 4, a RAR 5 and a 7z archive.
ZSTD_FRAME = bytes.fromhex("28b52ffd2022110100706c61696e20746578742c206e6f7468696e67207061636b6564"
                           "20696e736964650a")
LZ4_FRAME = bytes.fromhex("04224d186440a722000080706c61696e20746578742c206e6f7468696e672070616"
                          "36b656420696e736964650a00000000b3d241c7")
LZ4_LEGACY = bytes.fromhex("02214c1824000000f013706c61696e20746578742c206e6f7468696e67207061636b"
                           "656420696e736964650a")
RAR4 = b"Rar!\x1a\x07\x00\xcf\x90\x73\x00\x00\x0d\x00\x00\x00\x00\x00\x00\x00"
RAR5 = b"Rar!\x1a\x07\x01\x00\x33\x92\xb5\xe5\x0a\x01\x05\x06\x00\x05\x01\x01\x80\x80\x00"
SEVENZ = b"7z\xbc\xaf\x27\x1c\x00\x04" + bytes(24)
def v7_tar():
    # A ustar archive with its magic, version and every later header field cleared, and the
    # checksum written again: the pre-POSIX layout, which GNU tar and bsdtar still read.
    import tarfile
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as t:
        info = tarfile.TarInfo("lib/libvortx_ffi.so")
        info.size = len(TEXT)
        t.addfile(info, io.BytesIO(TEXT))
    tar = bytearray(buf.getvalue())
    tar[257:500] = bytes(243)
    tar[148:156] = b" " * 8
    tar[148:156] = b"%06o\0 " % sum(tar[:512])
    return bytes(tar)
# Header bytes of a native library, deflated by every archive below that holds it.
ELF = b"\x7fELF\x02\x01\x01\x00" + bytes(4 << 10)
LIB = b"lib/arm64-v8a/libvortx_ffi.so"
def forge(data, target):
    # Four bytes that, appended to data, make its CRC-32 equal target: walk the table back from the
    # target to find the entries each step must use, then pick the bytes that select them.
    import zlib
    table = []
    for i in range(256):
        c = i
        for _ in range(8):
            c = (c >> 1) ^ 0xEDB88320 if c & 1 else c >> 1
        table.append(c)
    top = {t >> 24: i for i, t in enumerate(table)}
    want, steps = target ^ 0xFFFFFFFF, []
    for _ in range(4):
        i = top[want >> 24]
        steps.insert(0, i)
        want = ((want ^ table[i]) << 8) & 0xFFFFFFFF
    state, out = zlib.crc32(data) ^ 0xFFFFFFFF, bytearray()
    for i in steps:
        out.append((state ^ i) & 0xFF)
        state = (state >> 8) ^ table[(state ^ out[-1]) & 0xFF]
    if zlib.crc32(data + out) != target:
        sys.exit("mkbin: the CRC forge failed")
    return bytes(out)
def handzip(members, version=20, flags=0, method=8, local_name=True, directory=True,
            zip64=False, absolute=0, cd_size=None, central_method=8, stored=False,
            descriptor=False, zip64_sizes=False, deferred=False, told=None):
    # Zip data built field by field, for shapes zipfile does not write. Bodies are deflated, or
    # kept as they are with stored=True. version, flags, method and local_name set the local
    # headers only, the directory keeps the real values unless central_method names another
    # method for it. directory=False stops after the local entries. absolute counts that many
    # bytes in front of the zip data in every offset. zip64 puts a zip64 end record and locator
    # between the directory and the end record, which keeps its real 32-bit values. cd_size
    # replaces the directory size in the end record. descriptor sets flag bit 3 in both headers,
    # zeroes the local CRC and sizes and writes them in a data descriptor after the body, the
    # way a zip written to a stream is laid out. deferred, with descriptor, zeroes the CRC and
    # sizes in the directory as well, so the two headers agree and only the descriptor holds
    # them. zip64_sizes leaves the local sizes to a zip64 extra field, while the directory keeps
    # the real 32-bit sizes. told gives the CRC and size both headers record in place of the real
    # ones.
    import zlib
    out, central = bytearray(), bytearray()
    for name, body in members:
        if stored:
            data = body
        else:
            packer = zlib.compressobj(9, zlib.DEFLATED, -15)
            data = packer.compress(body) + packer.flush()
        crc, size = told if told else (zlib.crc32(body), len(body))
        lname = name if local_name else b""
        both = 0x08 if descriptor else 0
        ccrc, cpacked, csize = (0, 0, 0) if deferred else (crc, len(data), size)
        central += struct.pack("<4s6H3L5H2L", b"PK\x01\x02", 20, 20, both, central_method, 0, 0x21,
                               ccrc, cpacked, csize, len(name), 0, 0, 0, 0, 0,
                               absolute + len(out)) + name
        lcrc, lcsize, lsize, extra = crc, len(data), size, b""
        if descriptor:
            lcrc = lcsize = lsize = 0
        if zip64_sizes:
            lcsize = lsize = 0xFFFFFFFF
            extra = struct.pack("<2H2Q", 1, 16, size, len(data))
        out += struct.pack("<4s2B4HL2L2H", b"PK\x03\x04", version, 0, flags | both, method, 0, 0x21,
                           lcrc, lcsize, lsize, len(lname), len(extra)) + lname + extra + data
        if descriptor:
            out += struct.pack("<4s3L", b"PK\x07\x08", crc, len(data), size)
    if not directory:
        return bytes(out)
    count, cd_offset = len(members), absolute + len(out)
    out += central
    if zip64:
        record = absolute + len(out)
        out += struct.pack("<4sQ2H2L4Q", b"PK\x06\x06", 44, 45, 45, 0, 0, count, count,
                           len(central), cd_offset)
        out += struct.pack("<4sLQL", b"PK\x06\x07", 0, record, 1)
    out += struct.pack("<4s4H2LH", b"PK\x05\x06", 0, 0, count, count,
                       len(central) if cd_size is None else cd_size, cd_offset, 0)
    return bytes(out)
if kind == "pe":
    at, size, sig = int(sys.argv[3], 0), int(sys.argv[4], 0), sys.argv[5].encode()
    data = bytearray(size)
    data[0:2] = b"MZ"
    data[0x3c:0x40] = at.to_bytes(4, "little")
    if at + len(sig) <= size:
        data[at:at + len(sig)] = sig
elif kind == "tar":
    import tarfile
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as t:
        body = b"plain text\n"
        info = tarfile.TarInfo("lib/libvortx_ffi.so")
        info.size = len(body)
        t.addfile(info, io.BytesIO(body))
    data = buf.getvalue()
elif kind == "stubzip":
    import zipfile
    how = sys.argv[3]
    def build(members, method=zipfile.ZIP_DEFLATED, level=None):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", method, compresslevel=level) as z:
            for name, body in members:
                z.writestr(name, body)
        return bytearray(buf.getvalue())
    # Larger than the 4 KiB zipfile reads first, so a member read of 8 bytes never reaches the
    # end of the member, where zipfile would check its CRC.
    macho = b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01" + b"\x00" * (12 << 10)
    def local_entries(members):
        z = build(members)
        return z[:z.find(b"PK\x01\x02")]
    if how == "native-name":
        z = build([("lib/arm64-v8a/libvortx_ffi.so", b"plain text under a library name\n")])
    elif how == "native-magic":
        z = build([("assets/blob.dat", b"\x7fELF\x02\x01\x01\x00 and the rest\n")])
    elif how == "member-mz":
        z = build([("tools/run.bin", b"MZ, then more than the eight bytes a member read takes\n")])
    elif how == "text":
        z = build([("docs/readme.txt", b"hello\n"), ("docs/notes.md", b"# notes\n")])
    elif how == "corrupt":
        z = bytearray(b"PK\x05\x06" + b"\xff" * 18)
    elif how == "encrypted":
        z = build([("docs/readme.txt", b"hello\n")], zipfile.ZIP_STORED)
        z[6] |= 1
        z[z.find(b"PK\x01\x02") + 8] |= 1
    elif how == "many":
        z = build([("docs/%05d.txt" % i, b"x") for i in range(5000)], zipfile.ZIP_STORED)
    elif how == "heavy":
        z = build([("docs/%04d.bin" % i, bytes(4096)) for i in range(3000)], zipfile.ZIP_STORED)
    elif how == "large":
        z = build([("docs/zeros.bin", bytes(17 << 20))], zipfile.ZIP_STORED)
    elif how == "straddle":
        z = build([("lib/libvortx_ffi.so", b"plain text\n")])
    elif how == "trailing":
        # Padded below: the directory ends up past the last 64 KiB, where zipfile stops looking.
        z = build([("lib/libvortx_ffi.dylib", macho)])
    elif how == "cd-stored":
        # Level 0 deflate keeps the bytes in stored blocks behind a short block header. The
        # directory then says stored while the local header still says deflate.
        z = build([("assets/data.bin", macho)], zipfile.ZIP_DEFLATED, 0)
        cd = z.find(b"PK\x01\x02")
        z[cd + 10:cd + 12] = zipfile.ZIP_STORED.to_bytes(2, "little")
    elif how == "two":
        z = build([("assets/data.bin", macho)]) + build([("docs/readme.txt", b"hello\n")])
    elif how == "orphan":
        z = local_entries([("assets/data.bin", macho)]) + build([("docs/readme.txt", b"hello\n")])
    elif how == "loc-only":
        z = local_entries([("assets/data.bin", macho)])
    elif how == "nested":
        # A deflated member that is itself an installer: a stub, then zip data holding the
        # library. Deflate hides the inner signatures from a read of the outer blob.
        inner = STUB + bytes(build([("lib/arm64-v8a/libvortx_ffi.so", TEXT)]))
        z = build([("tools/install.sh", inner)])
    elif how == "nested-rar":
        z = build([("tools/install.sh", STUB + RAR5)])
    elif how == "orphan-flags":
        # A local entry holding the library, outside the directory, with a reserved flag bit.
        z = (handzip([(LIB, ELF)], flags=0x0080, directory=False)
             + build([("docs/readme.txt", b"hello\n")]))
    elif how == "orphan-method":
        z = (handzip([(LIB, ELF)], method=0x4b1d, directory=False)
             + build([("docs/readme.txt", b"hello\n")]))
    elif how == "extra-eocd":
        # A bare end record with no directory, in front of an archive of text.
        z = b"PK\x05\x06" + bytes(18) + build([("docs/readme.txt", b"hello\n")])
    elif how == "loc-only-version":
        z = handzip([(LIB, ELF)], version=200, directory=False)
    elif how == "loc-only-flags":
        z = handzip([(LIB, ELF)], flags=0x8000, directory=False)
    elif how == "loc-only-noname":
        z = handzip([(LIB, ELF)], local_name=False, directory=False)
    elif how == "zip64-version":
        z = handzip([(LIB, ELF)], version=200, zip64=True)
    elif how == "zip64-flags":
        z = handzip([(LIB, ELF)], flags=0x8000, zip64=True)
    elif how == "zip64-noname":
        z = handzip([(LIB, ELF)], local_name=False, zip64=True)
    elif how == "zip64-method":
        z = handzip([(LIB, ELF)], method=0x4b1d, zip64=True)
    elif how == "eocd-offset":
        z = handzip([(LIB, ELF)], method=0x4b1d, absolute=len(STUB), cd_size=0)
    elif how == "nested-zip64":
        z = build([("tools/install.sh", STUB + handzip([(LIB, ELF)], version=200, zip64=True))])
    elif how == "spanned":
        # The split-archive marker in place of the stub, which unzip reads past.
        z = handzip([(LIB, ELF)], version=200, zip64=True)
    elif how in ("local-straddle", "sig-straddle", "sig-straddle-3"):
        z = local_entries([("assets/data.bin", macho)])
    elif how in ("eocd-straddle", "central-straddle"):
        # The local header names a method no zip tool knows, so only the directory and its end
        # record tell the probe this is zip data.
        z = build([("assets/data.bin", macho)])
        z[8:10] = (0x4b1d).to_bytes(2, "little")
    # Shapes libarchive (bsdtar, the macOS tar) extracts the library from. It reads only the low
    # byte of a local header method, so 0x0108 is deflate and 0x0100 is stored. Its streaming
    # reader opens a file that starts with PK 07 08 or PK00 and reads on to the local header;
    # its seeking reader searches forward for a directory header from the end record less the
    # directory size it records.
    elif how in ("la-marker", "la-pk00"):
        z = handzip([(LIB, ELF)], method=0x0108, directory=False)
    elif how == "la-stored":
        z = handzip([(LIB, ELF)], method=0x0100, stored=True, directory=False)
    elif how == "la-dir":
        z = handzip([(LIB, ELF)], method=0x0108, cd_size=46 + len(LIB) + 5)
    elif how == "la-dir-method":
        z = handzip([(LIB, ELF)], method=0x0108, central_method=0x0108, cd_size=46 + len(LIB) + 5)
    elif how == "la-loc-only":
        z = handzip([(LIB, ELF)], method=0x0108, directory=False)
    elif how == "la-nested":
        # An otherwise benign archive whose member is the la-marker shape.
        z = build([("docs/readme.txt", b"hello\n"),
                   ("tools/setup.dat", b"PK\x07\x08" + handzip([(LIB, ELF)], method=0x0108,
                                                               directory=False))])
    # Members whose name reads as a directory still carry bytes. zipfile on a POSIX host keeps a
    # backslash in a name, and unzip writes a member named payload\ as a file holding the
    # library (backslash-dir); a name ending in a slash holds the same bytes (slash-dir). A
    # member named after the library with a trailing backslash is that file name too
    # (backslash-name).
    elif how in ("backslash-dir", "slash-dir", "backslash-name"):
        name, body = {"backslash-dir": ("payload\\", ELF), "slash-dir": ("payload/", ELF),
                      "backslash-name": ("lib/libvortx_ffi.so\\", TEXT)}[how]
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zz:
            zz.writestr("docs/readme.txt", b"hello\n")
            info = zipfile.ZipInfo(name)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o100644 << 16
            zz.writestr(info, body)
        z = bytearray(buf.getvalue())
    # A plain text member whose local header leaves its CRC and sizes to a data descriptor, and
    # one that leaves its sizes to a zip64 extra field: each local header differs from the
    # directory, so each is refused, whatever the member holds.
    elif how == "descriptor":
        z = handzip([(b"docs/readme.txt", TEXT)], descriptor=True)
    elif how == "zip64-sizes":
        z = handzip([(b"docs/readme.txt", TEXT)], zip64_sizes=True)
    # A member under an innocent name whose two headers both leave its CRC and sizes to a data
    # descriptor. The headers agree, and zipfile reads the empty member the directory describes,
    # while the streaming reader of libarchive (a pipe into tar -xf -) inflates the body, or
    # reads a stored one on to its descriptor, and writes the library. It opens a file that
    # starts with PK 07 08 (deferred, deferred-stored) or PK00 (deferred-pk00). The same entry
    # behind a stub (deferred-stub), and the deferred shape as a member of an otherwise benign
    # archive (deferred-nested), count as well.
    elif how in ("deferred", "deferred-pk00", "deferred-stub"):
        z = handzip([(b"docs/a.bin", ELF)], descriptor=True, deferred=True)
    elif how == "deferred-stored":
        z = handzip([(b"docs/a.bin", ELF)], method=0, central_method=0, stored=True,
                    descriptor=True, deferred=True)
    elif how == "deferred-nested":
        z = build([("docs/readme.txt", b"hello\n"),
                   ("tools/setup.dat", b"PK\x07\x08" + handzip([(b"docs/a.bin", ELF)],
                                                               descriptor=True, deferred=True))])
    # A member under an innocent name whose two headers agree on a size of 0 and a CRC of 0, while
    # its body holds the library. zipfile stops at the size the headers give and reads nothing;
    # unzip unpacks the whole body and writes the library, warning of a bad CRC (short,
    # short-stored), or with no warning once four bytes appended to the body make its CRC 0
    # (short-forged, short-forged-stored). The forged shape as a member of an otherwise benign
    # archive (short-nested) counts as well.
    elif how in ("short", "short-stored", "short-forged", "short-forged-stored"):
        body = ELF + (forge(ELF, 0) if "forged" in how else b"")
        kept = how.endswith("stored")
        z = handzip([(b"docs/a.bin", body)], told=(0, 0), stored=kept, method=0 if kept else 8,
                    central_method=0 if kept else 8)
    elif how == "short-nested":
        z = build([("docs/readme.txt", b"hello\n"),
                   ("tools/setup.dat", STUB + handzip([(b"docs/a.bin", ELF + forge(ELF, 0))],
                                                      told=(0, 0)))])
    else:
        sys.exit("mkbin: unknown stubzip shape " + how)
    prefix = {"spanned": b"PK\x07\x08", "la-marker": b"PK\x07\x08", "la-stored": b"PK\x07\x08",
              "la-pk00": b"PK00", "deferred": b"PK\x07\x08", "deferred-stored": b"PK\x07\x08",
              "deferred-pk00": b"PK00"}.get(how, STUB)
    data = prefix + bytes(z)
    # Pad the stub so a record crosses the 1 MiB mark, where the probe moves from one read to the
    # next: a local header 10 bytes in, an end record 10 bytes in, a directory header 2 bytes in,
    # and a local header signature split in half, and split three bytes to one.
    cross = {"local-straddle": (b"PK\x03\x04", 10), "eocd-straddle": (b"PK\x05\x06", 10),
             "central-straddle": (b"PK\x01\x02", 2), "sig-straddle": (b"PK\x03\x04", 2),
             "sig-straddle-3": (b"PK\x03\x04", 3)}.get(how)
    if cross:
        at = len(STUB) + bytes(z).find(cross[0])
        data = STUB + b"#" * ((1 << 20) - cross[1] - at) + bytes(z)
    if how == "trailing":
        data += b"x" * (70 << 10)
    if how == "straddle":
        # Pad the stub so the 22-byte end-of-central-directory record crosses the 1 MiB mark,
        # where the probe moves from one read to the next.
        size = (1 << 20) + 10
        data = data[:17] + b"#" * (size - len(data)) + data[17:]
elif kind == "jar":
    import zipfile
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_STORED) as z:
        z.writestr("org/gradle/wrapper/GradleWrapperMain.class",
                   b"\xca\xfe\xba\xbe" + sys.argv[3].encode())
    data = buf.getvalue()
elif kind == "fmt":
    import bz2
    how = sys.argv[3]
    formats = {
        "bzip2": lambda: bz2.compress(TEXT),
        # An empty stream first: bzip2 -d reads on into the next one.
        "bzip2-empty-first": lambda: bz2.compress(b"") + bz2.compress(TEXT),
        # Skippable frames, at both ends of their magic range, in front of a real frame. zstd
        # and lz4 share the range and both skip the frame.
        "zstd-skippable": lambda: struct.pack("<LL", 0x184D2A5F, 4) + b"skip" + ZSTD_FRAME,
        "lz4-skippable": lambda: struct.pack("<LL", 0x184D2A50, 4) + b"skip" + LZ4_FRAME,
        # The v0.7 frame magic, which zstd still decodes.
        "zstd-legacy": lambda: b"\x27\xb5\x2f\xfd" + ZSTD_FRAME[4:],
        "lz4": lambda: LZ4_FRAME,
        "lz4-legacy": lambda: LZ4_LEGACY,
        "rar4": lambda: RAR4,
        "rar5": lambda: RAR5,
        "v7-tar": v7_tar,
        # unrar and 7-Zip find their archives behind a stub, the way self-extractors work.
        "rar-stub": lambda: STUB + RAR5,
        "7z-stub": lambda: STUB + SEVENZ,
        # The 8-byte RAR 5 signature split seven bytes to one across the 1 MiB mark, where the
        # probe moves from one read to the next.
        "rar-straddle": lambda: STUB + b"#" * ((1 << 20) - 7 - len(STUB)) + RAR5,
    }
    if how not in formats:
        sys.exit("mkbin: unknown fmt " + how)
    data = formats[how]()
elif kind == "png":
    # A real PNG: signature, IHDR, one IDAT and IEND, with valid CRCs. The IDAT stream is stored
    # (zlib level 0), so the scanline bytes sit in the file as they are, the way bytes that
    # happen to spell a zip signature sit in a real image. The payload replaces the first pixels.
    import zipfile, zlib
    how = sys.argv[3]
    def local(version=20, flags=0, method=8, nlen=8):
        return (b"PK\x03\x04" + struct.pack("<2B4HL2L2H", version, 0, flags, method, 0, 0, 0, 0, 0,
                                             nlen, 0) + b"name.txt")
    def eocd(cd_size, cd_offset):
        return b"PK\x05\x06" + struct.pack("<4H2LH", 0, 0, 1, 1, cd_size, cd_offset, 0)
    zipped = io.BytesIO()
    with zipfile.ZipFile(zipped, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("lib/arm64-v8a/libvortx_ffi.so", TEXT)
    payloads = {
        # A local header with one odd field each: a method no zip tool knows, a name that runs
        # past the end of the blob.
        "local-method": local(method=0x4b1d), "local-method-large": local(method=0x4b1d),
        "local-name": local(nlen=0xfff0),
        # An end record whose directory does not fit before it, and one whose directory fits
        # but does not start with a directory header.
        "eocd-outside": eocd(0x100, 0x7fff0000), "eocd-nodir": eocd(40, 9),
        # A real zip holding the library, inside the pixels.
        "zip": zipped.getvalue(),
        # A zip holding the library after IEND, its local header naming version 20.0 and its
        # directory reached through a zip64 locator.
        "zip64-tail": b"",
    }
    if how not in payloads:
        sys.exit("mkbin: unknown png shape " + how)
    width, rows = 1024, (5800 if how.endswith("-large") else 8)
    base = bytes(x * 7 & 0xff for x in range(width * 3))
    raw = bytearray()
    for y in range(rows):
        raw += b"\0" + base.translate(bytes((i + 3 * y) & 0xff for i in range(256)))
    raw[1:1 + len(payloads[how])] = payloads[how]
    def chunk(tag, body):
        return (struct.pack(">L", len(body)) + tag + body
                + struct.pack(">L", zlib.crc32(tag + body)))
    data = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2L5B", width, rows, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(raw), 0)) + chunk(b"IEND", b""))
    if how == "zip64-tail":
        data += handzip([(LIB, ELF)], version=200, zip64=True)
    if payloads[how] not in data:
        sys.exit("mkbin: the png payload did not survive the IDAT stream")
else:
    sys.exit("mkbin: unknown kind " + kind)
with open(out, "wb") as f:
    f.write(data)
'
mkbin() { python3 -I -c "$MKBIN_PY" "$@"; }

# Archive, compressed, PE and Git LFS headers under innocent names. A PE image counts only when
# the offset at 0x3c points at a "PE\0\0" signature inside the blob; the header sits past the
# first bytes, and once straddles the 1 MiB read boundary, so the probe has to follow it there.
# An LFS pointer hides its object from every content scan here, so a pointer is refused too.
new_repo artmagic
mkdir -p "$tmp/artmagic/assets"
printf 'PK\003\004\024\000\000\000' > "$tmp/artmagic/assets/zip.bin"
printf 'PK\005\006\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000' \
    > "$tmp/artmagic/assets/empty-zip.bin"
printf '\037\213\010\000\000\000\000\000' > "$tmp/artmagic/assets/gzip.bin"
printf '\3757zXZ\000\000\004' > "$tmp/artmagic/assets/xz.bin"
printf '\050\265\057\375\044\000\001\000' > "$tmp/artmagic/assets/zstd.bin"
printf '7z\274\257\047\034\000\004' > "$tmp/artmagic/assets/7z.bin"
mkbin pe "$tmp/artmagic/assets/pe.bin" 0x40 0x200 PE
mkbin pe "$tmp/artmagic/assets/pe-far.bin" 0x2000 0x2100 PE
mkbin pe "$tmp/artmagic/assets/pe-straddle.bin" 0xffffe 0x100100 PE
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%064d\nsize 4096\n' 0 \
    > "$tmp/artmagic/assets/model.bin"
mkbin tar "$tmp/artmagic/assets/bundle.dat"
git -C "$tmp/artmagic" add -A
git -C "$tmp/artmagic" commit --quiet -m "packed assets"
probe_expect artmagic magic assets/zip.bin assets/empty-zip.bin assets/gzip.bin assets/xz.bin \
    assets/zstd.bin assets/7z.bin assets/pe.bin assets/pe-far.bin assets/pe-straddle.bin \
    assets/model.bin assets/bundle.dat
push_expect_artifact artmagic "archive, PE and LFS header bytes are refused at push time" ""

# Text that merely starts with MZ, or mentions the LFS spec line, is not a binary. Neither is
# a line starting "oid sha256:" with no LFS word near it, nor an LFS note that names an oid
# inside a sentence rather than on a line of its own.
new_repo artmz
mkdir -p "$tmp/artmz/notes" "$tmp/artmz/assets"
printf 'MZ is where this note starts, and it runs well past the sixty-four bytes of a DOS header.\n' \
    > "$tmp/artmz/notes/mz.txt"
printf 'MZ\n' > "$tmp/artmz/notes/mz-short.txt"
printf 'Pointers begin: version https://git-lfs.github.com/spec/v1\n' > "$tmp/artmz/notes/lfs.md"
printf 'checksums\noid sha256:%064d\nsize 4096\n' 0 > "$tmp/artmz/notes/oid.txt"
printf 'A git-lfs pointer names its object as oid sha256:%064d and a size.\n' 0 \
    > "$tmp/artmz/notes/lfs-inline.md"
mkbin pe "$tmp/artmz/assets/mz-nope.bin" 0x40 0x200 NOPE
mkbin pe "$tmp/artmz/assets/mz-outside.bin" 0x1000 0x80 PE
git -C "$tmp/artmz" add -A
git -C "$tmp/artmz" commit --quiet -m "notes that start with MZ"
probe_silent artmz "text starting MZ, an MZ blob without a PE header and notes quoting LFS lines"

# Zip data behind a shell stub, under an innocent name: no archive name, no header bytes at
# the start, yet zip tools open it (self-extracting archives work this way). The probe has to
# find the archive and read its member list. A member counts when its name matches a name
# rule or its first bytes are native or archive header bytes; an MZ member counts as well,
# because its PE header lies past the 8 bytes a member read takes. An archive the probe
# cannot list in full within its limits (corrupt, encrypted, too many members, too many bytes
# read, too large) counts too: fail closed. The probe names the reason on stderr.
#
# Zip tools read further than zipfile does, so each disagreement counts as well: a directory
# past the last 64 KiB, where zipfile stops looking and unzip still finds it (trailing); a
# local header whose method differs from the directory's, which unzip and bsdtar follow
# (cd-stored: they inflate a Mach-O that zipfile reads as stored bytes); and zip entries the
# directory does not list, which `zip -FF` recovers: a second archive before the last one
# (two), a local entry outside the directory (orphan), local entries with no directory at all
# (loc-only).
#
# An installer packed inside an installer counts as well: a deflated member that is itself a
# stub followed by zip data holding the library (nested), or by RAR data (nested-rar). Deflate
# hides the inner signatures from a read of the outer blob, so the probe has to read the member.
#
# Every local header or end record signature anywhere in a blob opens it as zip data. The probe
# looks for them while it streams the blob, so a record that crosses the 1 MiB read boundary is
# still read: a local header (local-straddle), a local header signature split across the
# boundary with no other signature in the blob (sig-straddle), an end record whose local header
# names an unknown method (eocd-straddle), and the directory header that end record points at
# (central-straddle).
#
# Zip readers trust different fields. unzip, zipfile and bsdtar read past an odd version needed,
# reserved flag bits and an empty local name (unzip then takes the directory name), so local
# entries holding the library under each of those count: with no directory (loc-only-version,
# loc-only-flags, loc-only-noname), and in front of a directory reached through a zip64 locator,
# with real 32-bit values in the end record (zip64-version, zip64-flags, zip64-noname, and
# zip64-method, whose unknown local method zipfile ignores, reading the directory's), behind the
# split-archive marker unzip reads past (spanned) and inside a member (nested-zip64). So does a
# directory unzip finds only at its recorded offset, whatever size the end record gives
# (eocd-offset). Every local header and end record counts: an orphan local entry with a reserved
# flag bit or an unknown method (orphan-flags, orphan-method) and a bare end record with no
# directory (extra-eocd) are refused.
#
# Every member is read, whatever its name: a member named payload\ that unzip writes as a file
# holding the library (backslash-dir), a name ending in a slash that holds the same bytes
# (slash-dir), and the library name with a trailing backslash (backslash-name). A local header
# that leaves its CRC and sizes to a data descriptor (descriptor), or its sizes to a zip64 field
# (zip64-sizes), differs from the directory and is refused although the member is plain text.
# A local header signature split three bytes to one across the read boundary (sig-straddle-3)
# is still seen.
ZIP_SHAPES="native-name native-magic member-mz corrupt encrypted many heavy large straddle
trailing cd-stored two orphan loc-only nested nested-rar local-straddle eocd-straddle
central-straddle orphan-flags orphan-method extra-eocd loc-only-version loc-only-flags
loc-only-noname zip64-version zip64-flags zip64-noname zip64-method eocd-offset spanned
nested-zip64 sig-straddle sig-straddle-3 backslash-dir slash-dir backslash-name descriptor
zip64-sizes"
new_repo artzip
mkdir -p "$tmp/artzip/tools"
for shape in $ZIP_SHAPES text; do
    mkbin stubzip "$tmp/artzip/tools/$shape.sh" "$shape"
done
git -C "$tmp/artzip" add -A
git -C "$tmp/artzip" commit --quiet -m "installers"
zip_paths=""
for shape in $ZIP_SHAPES; do zip_paths="$zip_paths tools/$shape.sh"; done
# shellcheck disable=SC2086
probe_expect artzip archive $zip_paths
zip_out="$(cd "$tmp/artzip" && .git/scripts/scan-proprietary-engine.sh artifacts HEAD 2>&1)"
zip_rc=$?
note_expect "$zip_out" tools "native-name.sh:libvortx_ffi.so" "native-magic.sh:assets/blob.dat" \
    "member-mz.sh:tools/run.bin" "corrupt.sh:cannot be listed" "encrypted.sh:encrypted" \
    "many.sh:more than 4096 members" "heavy.sh:read more than" "large.sh:larger than" \
    "straddle.sh:libvortx_ffi.so" "trailing.sh:cannot be listed" \
    "cd-stored.sh:local header differs from the central directory (method)" \
    "two.sh:2 end-of-central-directory records" "orphan.sh:that no listed member starts at" \
    "loc-only.sh:cannot be listed" "nested.sh:member tools/install.sh holds zip data" \
    "nested-rar.sh:member tools/install.sh holds RAR data" \
    "local-straddle.sh:cannot be listed" \
    "eocd-straddle.sh:local header differs from the central directory (method)" \
    "central-straddle.sh:local header differs from the central directory (method)" \
    "orphan-flags.sh:that no listed member starts at" \
    "orphan-method.sh:that no listed member starts at" \
    "extra-eocd.sh:2 end-of-central-directory records" \
    "loc-only-version.sh:cannot be listed" "loc-only-flags.sh:cannot be listed" \
    "loc-only-noname.sh:cannot be listed" \
    "zip64-version.sh:libvortx_ffi.so matches a name rule" \
    "zip64-flags.sh:libvortx_ffi.so matches a name rule" \
    "zip64-noname.sh:libvortx_ffi.so matches a name rule" \
    "zip64-method.sh:libvortx_ffi.so matches a name rule" \
    "eocd-offset.sh:that no listed member starts at" \
    "spanned.sh:libvortx_ffi.so matches a name rule" \
    "nested-zip64.sh:member tools/install.sh holds zip data" \
    "sig-straddle.sh:cannot be listed" "sig-straddle-3.sh:cannot be listed" \
    'backslash-dir.sh:member payload\134 starts with native or archive header bytes' \
    "slash-dir.sh:member payload/ starts with native or archive header bytes" \
    'backslash-name.sh:member lib/libvortx_ffi.so\134 matches a name rule' \
    "descriptor.sh:local header differs from the central directory (CRC)" \
    "zip64-sizes.sh:local header differs from the central directory (compressed size)"
# The probe ran and reported the shapes above (exit 1), so the text archive's absence means it read
# that archive and found nothing.
if [ "$zip_rc" -eq 1 ] && probe_has "$zip_out" tools/native-name.sh archive \
   && ! grep -qF 'tools/text.sh' <<<"$zip_out"; then
    ok "artifacts: a zip of plain text behind a stub stays silent"
else
    bad "artifacts: a zip of plain text behind a stub was reported, or the probe did not run (exit $zip_rc)"
    printf '%s\n' "$zip_out" | sed 's/^/      /' >&2
fi
push_expect_artifact artzip "zip data behind a stub is refused at push time" ""

# The same directory past the last 64 KiB on its own, under a text name: a stub, a zip holding
# a Mach-O named libvortx_ffi.dylib, then 70 KiB of padding. unzip writes the library.
new_repo artziptail
mkdir -p "$tmp/artziptail/docs"
mkbin stubzip "$tmp/artziptail/docs/readme.txt" trailing
git -C "$tmp/artziptail" add -A
git -C "$tmp/artziptail" commit --quiet -m "readme"
probe_expect artziptail archive docs/readme.txt
push_expect_artifact artziptail "zip data whose directory sits past the last 64 KiB is refused at push time" ""

# The directory says stored, the local header says deflate: zipfile reads a deflate block
# header where unzip and bsdtar inflate a Mach-O.
new_repo artzipmethod
mkdir -p "$tmp/artzipmethod/docs"
mkbin stubzip "$tmp/artzipmethod/docs/notes.txt" cd-stored
git -C "$tmp/artzipmethod" add -A
git -C "$tmp/artzipmethod" commit --quiet -m "notes"
probe_expect artzipmethod archive docs/notes.txt
push_expect_artifact artzipmethod "a member whose local header method differs from the directory is refused at push time" ""

# A member named payload\ beside a readme, behind a stub, committed as tools/install.sh: zipfile
# keeps the backslash, and unzip writes payload\ as a file holding the library. A name that reads
# as a directory is no reason to leave a member unread.
new_repo artzipdirname
mkdir -p "$tmp/artzipdirname/tools"
mkbin stubzip "$tmp/artzipdirname/tools/install.sh" backslash-dir
git -C "$tmp/artzipdirname" add -A
git -C "$tmp/artzipdirname" commit --quiet -m "installer"
probe_expect artzipdirname archive tools/install.sh
push_refuses artzipdirname main "a member named payload with a trailing backslash" archive tools/install.sh

# Zip data that libarchive (bsdtar, the macOS tar) extracts the library from, while zipfile finds
# no archive, or no directory, in it. libarchive reads only the low byte of a local header method
# (0x0108 inflates, 0x0100 is stored), opens a file that starts with PK 07 08 or PK00 and reads on
# to the local header (la-marker, la-pk00, la-stored), and finds a directory by searching forward
# from the end record less the size it records (la-dir, and la-dir-method whose directory names
# 0x0108 too). The same local entry behind a stub with no directory (la-loc-only), and the
# la-marker shape as a member of an otherwise benign archive (la-nested), count as well. No test
# of the bytes around a signature says which reader extracts what, so every signature opens the
# blob: each shape is refused, by the probe and at push time.
LIBARCHIVE_SHAPES="la-marker la-pk00 la-stored la-dir la-dir-method la-loc-only la-nested"
new_repo artlibarchive
mkdir -p "$tmp/artlibarchive/tools"
la_paths=""
for shape in $LIBARCHIVE_SHAPES; do
    mkbin stubzip "$tmp/artlibarchive/tools/$shape.sh" "$shape"
    la_paths="$la_paths tools/$shape.sh"
done
git -C "$tmp/artlibarchive" add -A
git -C "$tmp/artlibarchive" commit --quiet -m "installers libarchive reads"
# shellcheck disable=SC2086
probe_expect artlibarchive archive $la_paths
la_out="$(cd "$tmp/artlibarchive" && .git/scripts/scan-proprietary-engine.sh artifacts HEAD 2>&1)"
note_expect "$la_out" tools "la-marker.sh:cannot be listed" "la-pk00.sh:cannot be listed" \
    "la-stored.sh:cannot be listed" "la-dir.sh:cannot be listed" "la-dir-method.sh:cannot be listed" \
    "la-loc-only.sh:cannot be listed" \
    "la-nested.sh:member tools/setup.dat holds zip data (cannot be listed"
# shellcheck disable=SC2086
push_refuses artlibarchive main "zip data libarchive reads" archive $la_paths

# A member whose CRC and sizes both of its headers leave to a data descriptor (flag bit 3). The two
# headers agree, so no mismatch shows, and zipfile reads the empty member the directory describes.
# libarchive's streaming reader (a pipe into tar -xf -) takes no size from either header: it
# inflates the body to its end, or reads a stored body on to its descriptor, and writes the library
# held under an innocent name. Every such member is refused, whatever it holds: behind PK 07 08
# (deferred, deferred-stored) or PK00 (deferred-pk00), behind a stub (deferred-stub), and as a
# member of an otherwise benign archive (deferred-nested).
DEFERRED_SHAPES="deferred deferred-pk00 deferred-stored deferred-stub deferred-nested"
new_repo artdeferred
mkdir -p "$tmp/artdeferred/tools"
deferred_paths=""
for shape in $DEFERRED_SHAPES; do
    mkbin stubzip "$tmp/artdeferred/tools/$shape.sh" "$shape"
    deferred_paths="$deferred_paths tools/$shape.sh"
done
git -C "$tmp/artdeferred" add -A
git -C "$tmp/artdeferred" commit --quiet -m "installers a streaming reader unpacks"
# shellcheck disable=SC2086
probe_expect artdeferred archive $deferred_paths
deferred_out="$(cd "$tmp/artdeferred" && .git/scripts/scan-proprietary-engine.sh artifacts HEAD 2>&1)"
note_expect "$deferred_out" tools \
    "deferred.sh:member docs/a.bin leaves its CRC and sizes to a data descriptor" \
    "deferred-pk00.sh:member docs/a.bin leaves its CRC and sizes to a data descriptor" \
    "deferred-stored.sh:member docs/a.bin leaves its CRC and sizes to a data descriptor" \
    "deferred-stub.sh:member docs/a.bin leaves its CRC and sizes to a data descriptor" \
    "deferred-nested.sh:member tools/setup.dat holds zip data (member docs/a.bin leaves its CRC and sizes to a data descriptor"
# shellcheck disable=SC2086
push_refuses artdeferred main "a member whose headers both leave its sizes to a data descriptor" \
    archive $deferred_paths

# A member whose two headers agree on a size smaller than its body. zipfile stops at that size and
# reads nothing, while unzip unpacks the whole body and writes the library under an innocent name:
# with a bad CRC warning when the CRC holds only for what zipfile reads (short, short-stored), and
# with none once four bytes appended to the body make its CRC hold for the whole of it
# (short-forged, short-forged-stored), also as a member of an otherwise benign archive
# (short-nested). The probe reads every body whole, past the size its headers give, so zipfile
# checks the CRC over all of it, and refuses a body that is not the size its headers give.
SHORT_SHAPES="short short-stored short-forged short-forged-stored short-nested"
new_repo artshort
mkdir -p "$tmp/artshort/tools"
short_paths=""
for shape in $SHORT_SHAPES; do
    mkbin stubzip "$tmp/artshort/tools/$shape.sh" "$shape"
    short_paths="$short_paths tools/$shape.sh"
done
git -C "$tmp/artshort" add -A
git -C "$tmp/artshort" commit --quiet -m "installers unzip unpacks in full"
# shellcheck disable=SC2086
probe_expect artshort archive $short_paths
short_out="$(cd "$tmp/artshort" && .git/scripts/scan-proprietary-engine.sh artifacts HEAD 2>&1)"
note_expect "$short_out" tools \
    "short.sh:member docs/a.bin cannot be read (BadZipFile: Bad CRC-32" \
    "short-stored.sh:member docs/a.bin cannot be read (BadZipFile: Bad CRC-32" \
    "short-forged.sh:member docs/a.bin unpacks to 4108 bytes where its headers say 0" \
    "short-forged-stored.sh:member docs/a.bin unpacks to 4108 bytes where its headers say 0" \
    "short-nested.sh:member tools/setup.dat holds zip data (member docs/a.bin unpacks to 4108 bytes where its headers say 0"
# shellcheck disable=SC2086
push_refuses artshort main "a member whose headers agree on a size smaller than its body" \
    archive $short_paths

# A zip signature turns up in genuine compressed bytes by chance, about twice in every 2^32
# bytes: in about 0.15 percent of 3 MB screenshots and 0.56 percent of 12 MB PNGs. The probe
# cannot tell such a signature from zip data some reader extracts (the libarchive shapes above),
# so it fails closed. Each image below is a real PNG whose pixels carry a signature with one odd
# field, and each is refused as rule "archive" with its reason on stderr: the large one because
# it is past the size the probe opens, the others because zipfile cannot list them. A genuine
# image refused this way takes the reviewed baseline route, tested further down. A real zip in
# the pixels, or after IEND, is refused as well.
PNG_CHANCE="local-method local-name eocd-outside eocd-nodir local-method-large"
new_repo artpng
mkdir -p "$tmp/artpng/screens"
png_paths=""
for shape in $PNG_CHANCE; do
    mkbin png "$tmp/artpng/screens/$shape.png" "$shape"
    png_paths="$png_paths screens/$shape.png"
done
git -C "$tmp/artpng" add -A
git -C "$tmp/artpng" commit --quiet -m "screenshots"
# shellcheck disable=SC2086
probe_expect artpng archive $png_paths
png_out="$(cd "$tmp/artpng" && .git/scripts/scan-proprietary-engine.sh artifacts HEAD 2>&1)"
note_expect "$png_out" screens "local-method.png:cannot be listed" "local-name.png:cannot be listed" \
    "eocd-outside.png:cannot be listed" "eocd-nodir.png:cannot be listed" \
    "local-method-large.png:larger than"
# shellcheck disable=SC2086
push_refuses artpng main "PNG images holding a zip signature by chance" archive $png_paths

new_repo artpngzip
mkdir -p "$tmp/artpngzip/screens"
mkbin png "$tmp/artpngzip/screens/shot.png" zip
mkbin png "$tmp/artpngzip/screens/tail.png" zip64-tail
git -C "$tmp/artpngzip" add -A
git -C "$tmp/artpngzip" commit --quiet -m "screenshot"
probe_expect artpngzip archive screens/shot.png screens/tail.png
push_expect_artifact artpngzip "a real zip inside the pixels of a PNG, or after IEND, is refused at push time" ""

# Git LFS pointers the way git-lfs reads them. It decodes the first 1024 bytes of a blob after
# trimming leading Unicode white space, wants git-media, hawser or git-lfs anywhere in them,
# and accepts the alpha version line http://git-media.io/v/2 besides the two above. Each of
# these smudges into an object fetched from the LFS server.
new_repo artlfs
mkdir -p "$tmp/artlfs/assets"
LFS_REST='oid sha256:%064d\nsize 4096\n'
printf "\\nversion https://git-lfs.github.com/spec/v1\\n$LFS_REST" 0 > "$tmp/artlfs/assets/newline.bin"
printf " version https://git-lfs.github.com/spec/v1\\n$LFS_REST" 0 > "$tmp/artlfs/assets/space.bin"
printf "\\302\\240version https://git-lfs.github.com/spec/v1\\n$LFS_REST" 0 > "$tmp/artlfs/assets/nbsp.bin"
printf "\\343\\200\\200\\t\\r\\nversion https://hawser.github.com/spec/v1\\r\\n$LFS_REST" 0 \
    > "$tmp/artlfs/assets/wide-space.bin"
printf "version http://git-media.io/v/2\\n$LFS_REST" 0 > "$tmp/artlfs/assets/git-media.bin"
git -C "$tmp/artlfs" add -A
git -C "$tmp/artlfs" commit --quiet -m "pointers"
probe_expect artlfs magic assets/newline.bin assets/space.bin assets/nbsp.bin \
    assets/wide-space.bin assets/git-media.bin
push_expect_artifact artlfs "LFS pointers after white space or with the git-media version are refused at push time" ""

# More compressed and archive formats under innocent names: bzip2 (BZh, a block size digit and
# the block magic, or the end-of-stream magic of an empty stream that bzip2 -d reads past), zstd
# and lz4 skippable frames in front of a real frame, the zstd v0.7 frame, lz4 frames and legacy
# frames, RAR 4 and RAR 5, and a pre-POSIX (v7) tar with no ustar magic but a valid header
# checksum. RAR and 7z data behind a stub counts too: unrar and 7-Zip find it there, the way
# self-extractors work, and so does a RAR 5 signature split seven bytes to one across the 1 MiB
# read boundary (rar-straddle), which pins how many bytes the probe carries from one read into
# the next.
FORMATS_MAGIC="bzip2 bzip2-empty-first zstd-skippable lz4-skippable zstd-legacy lz4 lz4-legacy
rar4 rar5 v7-tar"
FORMATS_STUB="rar-stub 7z-stub rar-straddle"
new_repo artformats
mkdir -p "$tmp/artformats/assets" "$tmp/artformats/tools"
formats_magic=""
for fmt in $FORMATS_MAGIC; do
    mkbin fmt "$tmp/artformats/assets/$fmt.bin" "$fmt"
    formats_magic="$formats_magic assets/$fmt.bin"
done
formats_stub=""
for fmt in $FORMATS_STUB; do
    mkbin fmt "$tmp/artformats/tools/$fmt.sh" "$fmt"
    formats_stub="$formats_stub tools/$fmt.sh"
done
git -C "$tmp/artformats" add -A
git -C "$tmp/artformats" commit --quiet -m "more packed assets"
# shellcheck disable=SC2086
probe_expect artformats magic $formats_magic
# shellcheck disable=SC2086
probe_expect artformats archive $formats_stub
push_expect_artifact artformats "bzip2, zstd, lz4, RAR, v7 tar and stub-prefixed RAR and 7z data are refused at push time" ""

# The artifact baseline lists blobs already public, or reviewed, as "<blob-oid> <path> # <reason>".
# CI and the pre-push hook filter probe output through it with the scanner's artifact-baseline
# mode. The key is the exact blob at the exact path: a changed blob at a baselined path is
# reported again, and so is a baselined blob at any other path.
new_repo artbase
mkdir -p "$tmp/artbase/gradle/wrapper" "$tmp/artbase/libs"
mkbin jar "$tmp/artbase/gradle/wrapper/gradle-wrapper.jar" one
git -C "$tmp/artbase" add -A
git -C "$tmp/artbase" commit --quiet -m "gradle wrapper"
base_oid="$(git -C "$tmp/artbase" rev-parse HEAD:gradle/wrapper/gradle-wrapper.jar)"
printf '# test baseline\n%s gradle/wrapper/gradle-wrapper.jar # the public wrapper\n' "$base_oid" \
    > "$tmp/artbase.baseline"
base_scanner="$tmp/artbase/.git/scripts/scan-proprietary-engine.sh"

baseline_filter() { # <baseline> <probe output>: sets filter_out and filter_rc
    filter_out="$(printf '%s\n' "$2" | "$base_scanner" artifact-baseline "$1" 2>&1)"
    filter_rc=$?
}

base_hits="$(cd "$tmp/artbase" && "$base_scanner" artifacts HEAD 2>&1)"
baseline_filter "$tmp/artbase.baseline" "$base_hits"
base_new="$filter_out"
if probe_has "$base_hits" gradle/wrapper/gradle-wrapper.jar name \
   && [ "$filter_rc" -eq 0 ] && [ -z "$base_new" ]; then
    ok "artifact baseline: the baselined blob at its path is filtered out (filter exit 0)"
else
    bad "artifact baseline: the baselined blob was not filtered out (filter exit $filter_rc)"
    printf '%s\n' "$base_hits" "$base_new" | sed 's/^/      /' >&2
fi

mkbin jar "$tmp/artbase/gradle/wrapper/gradle-wrapper.jar" two
git -C "$tmp/artbase" add -A
git -C "$tmp/artbase" commit --quiet -m "gradle wrapper update"
changed_oid="$(git -C "$tmp/artbase" rev-parse HEAD:gradle/wrapper/gradle-wrapper.jar)"
base_hits="$(cd "$tmp/artbase" && "$base_scanner" artifacts HEAD 2>&1)"
baseline_filter "$tmp/artbase.baseline" "$base_hits"
base_new="$filter_out"
if [ "$filter_rc" -eq 1 ] && [ "$changed_oid" != "$base_oid" ] \
   && probe_has "$base_new" gradle/wrapper/gradle-wrapper.jar name \
   && grep -q " $changed_oid name\$" <<<"$base_new"; then
    ok "artifact baseline: a changed blob at a baselined path is reported again (filter exit 1)"
else
    bad "artifact baseline: a changed blob at a baselined path was not reported (filter exit $filter_rc)"
    printf '%s\n' "$base_hits" "$base_new" | sed 's/^/      /' >&2
fi

git -C "$tmp/artbase" show "HEAD~1:gradle/wrapper/gradle-wrapper.jar" > "$tmp/artbase/libs/wrapper.jar"
git -C "$tmp/artbase" add -A
git -C "$tmp/artbase" commit --quiet -m "the old wrapper, elsewhere"
base_hits="$(cd "$tmp/artbase" && "$base_scanner" artifacts HEAD 2>&1)"
baseline_filter "$tmp/artbase.baseline" "$base_hits"
base_new="$filter_out"
if [ "$filter_rc" -eq 1 ] && probe_has "$base_new" libs/wrapper.jar name \
   && grep -q " $base_oid name\$" <<<"$base_new"; then
    ok "artifact baseline: a baselined blob at another path is reported (filter exit 1)"
else
    bad "artifact baseline: a baselined blob at another path was not reported (filter exit $filter_rc)"
    printf '%s\n' "$base_hits" "$base_new" | sed 's/^/      /' >&2
fi

# Both refusals must come from the filter itself, not from a usage error.
baseline_filter "$tmp/artbase.baseline" "not a probe line"
if [ "$filter_rc" -eq 2 ] && grep -q 'not an ARTIFACT line' <<<"$filter_out"; then
    ok "artifact baseline: input that is not probe output is an error (filter exit 2)"
else
    bad "artifact baseline: input that is not probe output gave filter exit $filter_rc"
    printf '%s\n' "$filter_out" | sed 's/^/      /' >&2
fi
baseline_filter "$tmp/no-such.baseline" ""
if [ "$filter_rc" -eq 2 ] && grep -q 'artifact baseline not readable' <<<"$filter_out"; then
    ok "artifact baseline: a missing baseline file is an error (filter exit 2)"
else
    bad "artifact baseline: a missing baseline file gave filter exit $filter_rc"
    printf '%s\n' "$filter_out" | sed 's/^/      /' >&2
fi

# A baseline line that is not blank, a comment or an entry is an error too, not a line that
# lists nothing: a mistyped entry must not pass for a reviewed one, nor a file that is not a
# baseline at all.
printf '# test baseline\n\n%s gradle/wrapper/gradle-wrapper.jar # the public wrapper\nnot an entry\n' \
    "$base_oid" > "$tmp/artbase-bad.baseline"
baseline_filter "$tmp/artbase-bad.baseline" ""
if [ "$filter_rc" -eq 2 ] && grep -q 'line 4 is not a comment or an entry' <<<"$filter_out"; then
    ok "artifact baseline: a line that is not a comment or an entry is an error (filter exit 2)"
else
    bad "artifact baseline: a line that is not a comment or an entry gave filter exit $filter_rc"
    printf '%s\n' "$filter_out" | sed 's/^/      /' >&2
fi

# The real baseline lists this repository's tracked Gradle wrapper jar by its exact blob, and
# nothing else at that path.
wrapper_path="android/gradle/wrapper/gradle-wrapper.jar"
real_oid="$(git -C "$REPO" hash-object --no-filters "$REPO/$wrapper_path" 2>/dev/null)"
real_line="ARTIFACT $ZERO $wrapper_path $real_oid name"
other_line="ARTIFACT $ZERO $wrapper_path 1111111111111111111111111111111111111111 name"
baseline_filter "$REPO/.github/engine-leak-artifact-baseline.txt" "$real_line"
base_new="$filter_out"
real_rc=$filter_rc
baseline_filter "$REPO/.github/engine-leak-artifact-baseline.txt" "$other_line"
other_new="$filter_out"
if [ -n "$real_oid" ] && [ "$real_rc" -eq 0 ] && [ -z "$base_new" ] \
   && [ "$filter_rc" -eq 1 ] && [ "$other_new" = "$other_line" ]; then
    ok "artifact baseline: the tracked $wrapper_path is baselined by its exact blob only"
else
    bad "artifact baseline: $wrapper_path blob ${real_oid:-?}: filter exit $real_rc, other blob exit $filter_rc"
    printf '%s\n' "$base_new" "$other_new" | sed 's/^/      /' >&2
fi

# The reviewed baseline route at push time. The hook filters the probe's hits through
# .github/engine-leak-artifact-baseline.txt as it is at the destination's remote-tracking default
# branch: the branch refs/remotes/<remote>/HEAD names, else refs/remotes/<remote>/main. It never
# reads the file from the commits being pushed, the index or the working tree, so a push cannot
# list its own files. A genuine image refused by chance gets through once a reviewed commit that
# lists its exact blob and path has landed on the default branch (it carries no binary, so it
# pushes) and been fetched. A baseline there that cannot be read, or that the artifact-baseline
# mode rejects, refuses the push.
ROUTE_BASELINE=".github/engine-leak-artifact-baseline.txt"

push_passes() { # <repo> <branch> <label>: the push succeeds with no guard output and the remote holds the branch
    push_branch "$1" "$2"
    if [ "$push_rc" -eq 0 ] \
       && ! grep -qE 'PUSH BLOCKED|ARTIFACT|engine leak guard|scan-proprietary-engine' <<<"$push_out" \
       && [ "$(git --git-dir="$tmp/$1.git" rev-parse -q --verify "refs/heads/$2")" \
            = "$(git -C "$tmp/$1" rev-parse "$2")" ]; then
        ok "$3 (push exit 0, no guard output)"
    else
        bad "$3: push exit $push_rc"
        printf '%s\n' "$push_out" | sed 's/^/      /' >&2
    fi
}

push_fails_on_baseline() { # <repo> <branch> <label> <reason>: the push is refused over the baseline itself, and the remote never gets the branch
    push_branch "$1" "$2"
    if [ "$push_rc" -ne 0 ] && grep -q 'PUSH BLOCKED' <<<"$push_out" \
       && grep -qF "artifact baseline at refs/remotes/origin/main:$ROUTE_BASELINE" <<<"$push_out" \
       && grep -qF "$4" <<<"$push_out" \
       && ! git --git-dir="$tmp/$1.git" rev-parse -q --verify "refs/heads/$2" >/dev/null; then
        ok "$3 (push exit $push_rc, $4)"
    else
        bad "$3: push exit $push_rc, or the refusal does not name the baseline and $4"
        printf '%s\n' "$push_out" | sed 's/^/      /' >&2
    fi
}

review_push() { # <label>: commits every change in the reviewer's clone and pushes it to origin main
    local out rc
    git -C "$tmp/artroute-review" commit --quiet -am "$1"
    out="$(cd "$tmp/artroute-review" && git push origin main 2>&1)"
    rc=$?
    if [ "$rc" -eq 0 ] && ! grep -qE 'PUSH BLOCKED|ARTIFACT' <<<"$out"; then
        ok "baseline route: $1: a baseline commit carries no binary and pushes (exit 0)"
    else
        bad "baseline route: $1: the baseline commit did not push (exit $rc)"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    fi
}

new_repo artroute
mkdir -p "$tmp/artroute/.github" "$tmp/artroute/screens"
printf '# reviewed artifact baseline\n' > "$tmp/artroute/$ROUTE_BASELINE"
git -C "$tmp/artroute" add -A
git -C "$tmp/artroute" commit --quiet -m "an artifact baseline that lists nothing yet"
push_passes artroute main "baseline route: the default branch and its baseline push"
git -C "$tmp/artroute" checkout --quiet -b shots
mkbin png "$tmp/artroute/screens/shot.png" local-method
git -C "$tmp/artroute" add -A
git -C "$tmp/artroute" commit --quiet -m "a screenshot"
route_oid="$(git -C "$tmp/artroute" rev-parse HEAD:screens/shot.png)"
route_entry="$route_oid screens/shot.png # reviewed: a genuine screenshot"

# (a) A PNG holding a zip signature by chance is refused.
push_refuses artroute shots "baseline route: a PNG holding a zip signature by chance" archive screens/shot.png

# (b) Listing it in the baseline in the same push does not help: the commit, the index and the
# working tree all list it, and the refusal names the baseline it did read.
printf '%s\n' "$route_entry" >> "$tmp/artroute/$ROUTE_BASELINE"
git -C "$tmp/artroute" add -A
git -C "$tmp/artroute" commit --quiet -m "list the screenshot in the same push"
push_refuses artroute shots "baseline route: the PNG listed in the commits being pushed" archive screens/shot.png
if grep -qF "refs/remotes/origin/main:$ROUTE_BASELINE" <<<"$push_out"; then
    ok "baseline route: the refusal names the baseline it read, refs/remotes/origin/main:$ROUTE_BASELINE"
else
    bad "baseline route: the refusal does not name refs/remotes/origin/main:$ROUTE_BASELINE"
    printf '%s\n' "$push_out" | sed 's/^/      /' >&2
fi
git -C "$tmp/artroute" reset --quiet --hard HEAD~1

# (c) A reviewed commit lists it on the default branch first, from another clone. Until that is
# fetched the push is still refused; once fetched, it passes.
git clone --quiet --branch main "file://$tmp/artroute.git" "$tmp/artroute-review" >/dev/null 2>&1
git -C "$tmp/artroute-review" config user.name "engine leak guard verify"
git -C "$tmp/artroute-review" config user.email "guard-verify@vortx.invalid"
install_guard "$tmp/artroute-review"
printf '%s\n' "$route_entry" >> "$tmp/artroute-review/$ROUTE_BASELINE"
review_push "list a reviewed screenshot in the artifact baseline"
push_refuses artroute shots "baseline route: before the reviewed entry is fetched" archive screens/shot.png
git -C "$tmp/artroute" fetch --quiet origin
push_passes artroute shots "baseline route: once the reviewed entry on the default branch is fetched, the PNG pushes"

# The default branch is the one refs/remotes/origin/HEAD names, when it names one. Pointed at a
# branch whose baseline lists nothing, the same PNG in a new commit is refused although
# origin/main lists it; pointed back at main, it passes.
git -C "$tmp/artroute" push --quiet origin "$(git -C "$tmp/artroute" rev-list --max-parents=0 origin/main):refs/heads/trunk" >/dev/null 2>&1
git -C "$tmp/artroute" remote set-head origin trunk >/dev/null
git -C "$tmp/artroute" checkout --quiet -b shots-again origin/main
mkdir -p "$tmp/artroute/screens"
git -C "$tmp/artroute" show shots:screens/shot.png > "$tmp/artroute/screens/shot.png"
git -C "$tmp/artroute" add -A
git -C "$tmp/artroute" commit --quiet -m "the screenshot again"
push_refuses artroute shots-again "baseline route: origin/HEAD names a branch whose baseline lists nothing" archive screens/shot.png
git -C "$tmp/artroute" remote set-head origin main >/dev/null
push_passes artroute shots-again "baseline route: origin/HEAD names main again, the PNG pushes"

# (d) A changed blob at the reviewed path is refused, and the refusal names the new blob.
git -C "$tmp/artroute" checkout --quiet shots
mkbin png "$tmp/artroute/screens/shot.png" local-name
git -C "$tmp/artroute" add -A
git -C "$tmp/artroute" commit --quiet -m "a different screenshot at the reviewed path"
changed_png="$(git -C "$tmp/artroute" rev-parse HEAD:screens/shot.png)"
push_refuses artroute shots "baseline route: a changed blob at the reviewed path" archive screens/shot.png
if [ "$changed_png" != "$route_oid" ] && grep -q " $changed_png archive\$" <<<"$push_out"; then
    ok "baseline route: the refusal names the changed blob $changed_png"
else
    bad "baseline route: the refusal does not name the changed blob $changed_png"
    printf '%s\n' "$push_out" | sed 's/^/      /' >&2
fi
git -C "$tmp/artroute" reset --quiet --hard HEAD~1

# (e) The reviewed blob at another path is refused.
cp "$tmp/artroute/screens/shot.png" "$tmp/artroute/screens/copy.png"
git -C "$tmp/artroute" add -A
git -C "$tmp/artroute" commit --quiet -m "the reviewed screenshot, elsewhere"
push_refuses artroute shots "baseline route: the reviewed blob at another path" archive screens/copy.png
git -C "$tmp/artroute" reset --quiet --hard HEAD~1

# (f) A baseline at the remote tip that the artifact-baseline mode rejects fails the push closed,
# although it still lists the PNG.
printf 'this line is not an entry\n' >> "$tmp/artroute-review/$ROUTE_BASELINE"
review_push "a malformed line in the artifact baseline"
git -C "$tmp/artroute" fetch --quiet origin
git -C "$tmp/artroute" checkout --quiet -b shots-bad origin/main
mkdir -p "$tmp/artroute/screens"
git -C "$tmp/artroute" show shots:screens/shot.png > "$tmp/artroute/screens/shot.png"
git -C "$tmp/artroute" add -A
git -C "$tmp/artroute" commit --quiet -m "the screenshot over a malformed baseline"
push_fails_on_baseline artroute shots-bad \
    "baseline route: a baseline at the remote tip that the artifact-baseline mode rejects fails closed" \
    "not a comment or an entry"

# A baseline path at the remote tip that is not a regular file cannot be read as one: refused.
new_repo artroutedir
mkdir -p "$tmp/artroutedir/$ROUTE_BASELINE" "$tmp/artroutedir/screens"
printf '%s\n' "$route_entry" > "$tmp/artroutedir/$ROUTE_BASELINE/entries"
git -C "$tmp/artroutedir" add -A
git -C "$tmp/artroutedir" commit --quiet -m "a directory where the baseline belongs"
push_passes artroutedir main "baseline route: a directory at the baseline path pushes when nothing is refused"
git -C "$tmp/artroutedir" checkout --quiet -b shots
git -C "$tmp/artroute" show shots:screens/shot.png > "$tmp/artroutedir/screens/shot.png"
git -C "$tmp/artroutedir" add -A
git -C "$tmp/artroutedir" commit --quiet -m "a screenshot"
push_fails_on_baseline artroutedir shots \
    "baseline route: a baseline path at the remote tip that is not a regular file fails closed" \
    "is not a regular file"

# A baseline at the remote tip that git cannot read refuses the push, naming why: a missing blob
# (git show fails), then a missing tree above it (git ls-tree fails). The screenshot branch starts
# below the baseline commit, so nothing but the hook's baseline step reads the missing objects,
# and the baseline lists the screenshot, so only that step can refuse it for this reason.
new_repo artrouteread
printf '# base\n' > "$tmp/artrouteread/README.md"
git -C "$tmp/artrouteread" add -A
git -C "$tmp/artrouteread" commit --quiet -m "base"
git -C "$tmp/artrouteread" checkout --quiet -b shots
mkdir -p "$tmp/artrouteread/screens"
git -C "$tmp/artroute" show shots:screens/shot.png > "$tmp/artrouteread/screens/shot.png"
git -C "$tmp/artrouteread" add -A
git -C "$tmp/artrouteread" commit --quiet -m "a screenshot"
git -C "$tmp/artrouteread" checkout --quiet main
mkdir -p "$tmp/artrouteread/.github"
printf '%s\n' "$route_entry" > "$tmp/artrouteread/$ROUTE_BASELINE"
git -C "$tmp/artrouteread" add -A
git -C "$tmp/artrouteread" commit --quiet -m "list the screenshot"
push_passes artrouteread main "baseline route: a baseline commit to read from pushes"
read_blob="$(git -C "$tmp/artrouteread" rev-parse "main:$ROUTE_BASELINE")"
read_tree="$(git -C "$tmp/artrouteread" rev-parse main:.github)"
rm -f "$tmp/artrouteread/.git/objects/${read_blob:0:2}/${read_blob:2}"
if git -C "$tmp/artrouteread" cat-file -e "$read_blob" 2>/dev/null; then
    bad "baseline route: setup did not remove the baseline blob"
else
    push_fails_on_baseline artrouteread shots \
        "baseline route: a baseline blob at the remote tip that git cannot read fails closed" \
        "cannot be read"
fi
rm -f "$tmp/artrouteread/.git/objects/${read_tree:0:2}/${read_tree:2}"
if git -C "$tmp/artrouteread" cat-file -e "$read_tree" 2>/dev/null; then
    bad "baseline route: setup did not remove the tree above the baseline"
else
    push_fails_on_baseline artrouteread shots \
        "baseline route: a tree above the baseline at the remote tip that git cannot read fails closed" \
        "cannot be read"
fi

# A baseline filter that exits 1 and prints nothing has not said which hits remain: refused, never
# read as "none remain". The scanner here wraps the real one and fails that way in its
# artifact-baseline mode only.
new_repo artroutefilter
mkdir -p "$tmp/artroutefilter/.github"
printf '# reviewed artifact baseline\n' > "$tmp/artroutefilter/$ROUTE_BASELINE"
git -C "$tmp/artroutefilter" add -A
git -C "$tmp/artroutefilter" commit --quiet -m "an artifact baseline that lists nothing"
push_passes artroutefilter main "baseline route: an empty baseline pushes"
git -C "$tmp/artroutefilter" checkout --quiet -b topic
mkdir -p "$tmp/artroutefilter/lib"
printf 'plain text under a library name\n' > "$tmp/artroutefilter/lib/x.so"
git -C "$tmp/artroutefilter" add -A
git -C "$tmp/artroutefilter" commit --quiet -m "a library"
mv "$tmp/artroutefilter/.git/scripts/scan-proprietary-engine.sh" "$tmp/artroutefilter/.git/scripts/real-scan.sh"
cat > "$tmp/artroutefilter/.git/scripts/scan-proprietary-engine.sh" <<'EOF'
#!/usr/bin/env bash
# The real scanner, except that its artifact-baseline mode exits 1 and prints nothing.
if [ "${1:-}" = artifact-baseline ]; then cat > /dev/null; exit 1; fi
exec "$(dirname "$0")/real-scan.sh" "$@"
EOF
chmod +x "$tmp/artroutefilter/.git/scripts/scan-proprietary-engine.sh"
push_fails_on_baseline artroutefilter topic \
    "baseline route: a baseline filter that exits 1 and prints nothing fails closed" \
    "could not be applied"

# The route trusts the destination's remote-tracking refs and nothing else. A symbolic ref there
# that ends at a local branch is not the destination's default branch, whether origin/HEAD names
# the branch directly or through another symbolic ref, or origin/main is itself such a ref: a
# baseline written in this clone must not let its own file through. Nor may such a ref hide the
# commits being pushed: origin/HEAD pointed at the branch being pushed leaves them all to be read.
self_baseline_repo() { # <repo>: origin has main with an empty baseline; topic adds lib/x.so; the local branch selfbl lists it
    local name="$1" oid
    new_repo "$name"
    mkdir -p "$tmp/$name/.github"
    printf '# reviewed artifact baseline\n' > "$tmp/$name/$ROUTE_BASELINE"
    git -C "$tmp/$name" add -A
    git -C "$tmp/$name" commit --quiet -m "an artifact baseline that lists nothing"
    git -C "$tmp/$name" push --quiet origin main >/dev/null 2>&1
    git -C "$tmp/$name" checkout --quiet -b topic
    mkdir -p "$tmp/$name/lib"
    printf 'plain text under a library name\n' > "$tmp/$name/lib/x.so"
    git -C "$tmp/$name" add -A
    git -C "$tmp/$name" commit --quiet -m "a library"
    oid="$(git -C "$tmp/$name" rev-parse HEAD:lib/x.so)"
    git -C "$tmp/$name" checkout --quiet -b selfbl main
    printf '%s lib/x.so # listed in this clone only\n' "$oid" >> "$tmp/$name/$ROUTE_BASELINE"
    git -C "$tmp/$name" commit --quiet -am "list the library in a local baseline"
    git -C "$tmp/$name" checkout --quiet topic
}

push_refuses_local_ref() { # <repo> <label> <baseline the refusal names>
    push_refuses "$1" topic "$2" name lib/x.so
    if grep -qF "Baseline    : $3" <<<"$push_out"; then
        ok "$2: the refusal names the baseline it read, $3"
    else
        bad "$2: the refusal does not name the baseline $3"
        printf '%s\n' "$push_out" | sed 's/^/      /' >&2
    fi
    if git --git-dir="$tmp/$1.git" rev-parse -q --verify refs/heads/topic >/dev/null; then
        bad "$2: the remote holds topic, the library was published"
    fi
}

self_baseline_repo artrouteself
git -C "$tmp/artrouteself" symbolic-ref refs/remotes/origin/HEAD refs/heads/selfbl
push_refuses_local_ref artrouteself "baseline route: origin/HEAD names a local branch that lists the file" \
    "refs/remotes/origin/main:$ROUTE_BASELINE"

self_baseline_repo artroutechain
git -C "$tmp/artroutechain" symbolic-ref refs/remotes/origin/alias refs/heads/selfbl
git -C "$tmp/artroutechain" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/alias
push_refuses_local_ref artroutechain \
    "baseline route: origin/HEAD names a local branch that lists the file through another symbolic ref" \
    "refs/remotes/origin/main:$ROUTE_BASELINE"

self_baseline_repo artroutemain
git -C "$tmp/artroutemain" symbolic-ref refs/remotes/origin/main refs/heads/selfbl
push_refuses_local_ref artroutemain \
    "baseline route: origin/main is a symbolic ref to a local branch that lists the file" \
    "none"

self_baseline_repo artroutetip
git -C "$tmp/artroutetip" symbolic-ref refs/remotes/origin/HEAD refs/heads/topic
push_refuses_local_ref artroutetip "baseline route: origin/HEAD names the branch being pushed" \
    "refs/remotes/origin/main:$ROUTE_BASELINE"

# CI's pushed-ref job applies the artifact baseline as the default branch holds it, as the hook
# does, never as the pushed ref holds it: a push made where no hook is installed cannot quiet the
# alarm by listing its own file, and a file a reviewed commit listed on the default branch passes
# without a rebase onto it. The job's own script is read out of the workflow and run in a clone
# laid out the way actions/checkout lays one out with fetch-depth 0. The scratch repository here
# has no hook installed, the way a push from a fresh clone or the web reaches CI.
WORKFLOW_STEP_PY='
import sys
lines = open(sys.argv[1]).read().split("\n")
named = [i for i, l in enumerate(lines) if l.strip() == "- name: " + sys.argv[2]]
if len(named) != 1:
    sys.exit("workflow: no single step named " + sys.argv[2])
step = len(lines[named[0]]) - len(lines[named[0]].lstrip())
i = named[0] + 1
while i < len(lines) and lines[i].strip() != "run: |":
    if lines[i].strip() and len(lines[i]) - len(lines[i].lstrip()) <= step:
        sys.exit("workflow: the step has no run block")
    i += 1
body, indent = [], None
for line in lines[i + 1:]:
    if not line.strip():
        body.append("")
        continue
    n = len(line) - len(line.lstrip())
    indent = n if indent is None else indent
    if n < indent:
        break
    body.append(line[indent:])
if not "".join(body).strip():
    sys.exit("workflow: the run block is empty")
print("\n".join(body))
'
ci_step="$(python3 -I -c "$WORKFLOW_STEP_PY" "$REPO/.github/workflows/engine-leak-guard.yml" \
    "Scan the ref that was just pushed")" || bad "ci: cannot read the pushed-ref step out of the workflow"

ci_run() { # <commit> <label> <expected exit>: runs the pushed-ref step on that commit as a new ref
    local out rc
    git -C "$tmp/artci-run" fetch --quiet origin
    git -C "$tmp/artci-run" checkout --quiet --detach "$1"
    out="$(cd "$tmp/artci-run" && env BEFORE="$ZERO" AFTER="$1" PUSHED_REF=refs/heads/ci \
        DEFAULT_BRANCH=main bash -c "$ci_step" 2>&1)"
    rc=$?
    if [ "$3" -eq 1 ] && [ "$rc" -eq 1 ] && probe_has "$out" screens/shot.png archive \
       && grep -q '::error::' <<<"$out"; then
        ok "ci: $2 (pushed-ref step exit 1, names screens/shot.png)"
    elif [ "$3" -eq 0 ] && [ "$rc" -eq 0 ] && grep -q '^clean: ' <<<"$out"; then
        ok "ci: $2 (pushed-ref step exit 0, clean)"
    else
        bad "ci: $2: pushed-ref step exit $rc, expected $3"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    fi
}

git init --quiet --bare "$tmp/artci.git"
git init --quiet -b main "$tmp/artci"
git -C "$tmp/artci" config user.name "engine leak guard verify"
git -C "$tmp/artci" config user.email "guard-verify@vortx.invalid"
git -C "$tmp/artci" remote add origin "file://$tmp/artci.git"
mkdir -p "$tmp/artci/scripts" "$tmp/artci/.github" "$tmp/artci/screens"
cp "$SRC_SCANNER" "$tmp/artci/scripts/scan-proprietary-engine.sh"
chmod +x "$tmp/artci/scripts/scan-proprietary-engine.sh"
printf '# reviewed artifact baseline\n' > "$tmp/artci/$ROUTE_BASELINE"
printf '# engine snapshots already public\n' > "$tmp/artci/.github/engine-leak-baseline.txt"
git -C "$tmp/artci" add -A
git -C "$tmp/artci" commit --quiet -m "the scanner and a baseline that lists nothing"
git -C "$tmp/artci" push --quiet origin main >/dev/null 2>&1
git -C "$tmp/artci" checkout --quiet -b self-listed
git -C "$tmp/artroute" show shots:screens/shot.png > "$tmp/artci/screens/shot.png"
printf '%s\n' "$route_entry" >> "$tmp/artci/$ROUTE_BASELINE"
git -C "$tmp/artci" add -A
git -C "$tmp/artci" commit --quiet -m "a screenshot that lists itself"
git -C "$tmp/artci" checkout --quiet -b not-rebased main
mkdir -p "$tmp/artci/screens"
git -C "$tmp/artroute" show shots:screens/shot.png > "$tmp/artci/screens/shot.png"
git -C "$tmp/artci" add -A
git -C "$tmp/artci" commit --quiet -m "a screenshot, before the reviewed entry landed"
git -C "$tmp/artci" push --quiet origin self-listed not-rebased >/dev/null 2>&1
git clone --quiet "file://$tmp/artci.git" "$tmp/artci-run" >/dev/null 2>&1
ci_run "$(git -C "$tmp/artci" rev-parse self-listed)" \
    "a pushed ref that lists its own file in its baseline is still reported" 1
ci_run "$(git -C "$tmp/artci" rev-parse not-rebased)" \
    "a file not yet listed on the default branch is reported" 1
git -C "$tmp/artci" checkout --quiet main
printf '%s\n' "$route_entry" >> "$tmp/artci/$ROUTE_BASELINE"
git -C "$tmp/artci" commit --quiet -am "list a reviewed screenshot in the artifact baseline"
git -C "$tmp/artci" push --quiet origin main >/dev/null 2>&1
ci_run "$(git -C "$tmp/artci" rev-parse not-rebased)" \
    "once a reviewed entry is on the default branch, a ref that was not rebased onto it is clean" 0

# Content hidden from the marker sweep. A committed .gitattributes can mark engine source
# binary, -diff or -text, and a NUL byte makes git treat a file as binary; `git grep -I` skips
# both. The sweep must read every blob as bytes whatever its attributes say. Each case first
# proves the file really is binary to git (git grep -I does not list it), then requires the
# markers probe to list it and the push to be refused.
marker_expect() { # <repo> <label> <file>...
    local name="$1" label="$2" out rc path missed=0 skipped
    shift 2
    skipped="$(git -C "$tmp/$name" grep -I -l -F -e "$MARKER_SPDX" HEAD -- . 2>&1)"
    if [ -n "$skipped" ]; then
        bad "markers: $label: setup did not hide the files from git grep -I"
        printf '%s\n' "$skipped" | sed 's/^/      /' >&2
        return
    fi
    out="$(cd "$tmp/$name" && .git/scripts/scan-proprietary-engine.sh markers HEAD 2>&1)"
    rc=$?
    for path in "$@"; do
        if [ "$rc" -eq 1 ] && grep -qxF "MARKER   HEAD $path" <<<"$out"; then
            ok "markers: $label: $path is listed"
        else
            bad "markers: $label: $path is not listed (probe exit $rc)"
            missed=1
        fi
    done
    [ "$missed" -eq 0 ] || printf '%s\n' "$out" | sed 's/^/      /' >&2
    out="$(cd "$tmp/$name" && env VORTX_ALLOW_PROPRIETARY_ENGINE_PUSH_TO_PUBLIC= git push origin main 2>&1)"
    rc=$?
    if [ "$rc" -ne 0 ] && grep -q 'PUSH BLOCKED' <<<"$out" \
       && grep -q 'MARKER' <<<"$out"; then
        ok "markers: $label: the push is refused (exit $rc, MARKER)"
    else
        bad "markers: $label: the push was not refused by the marker sweep (exit $rc)"
        printf '%s\n' "$out" | sed 's/^/      /' >&2
    fi
}

new_repo markattr
printf '*.rs binary\n*.dat -diff -text\n' > "$tmp/markattr/.gitattributes"
mkdir -p "$tmp/markattr/hidden"
printf '// SPDX-License-Identifier: %s\nfn main() {}\n' "$MARKER_SPDX" > "$tmp/markattr/hidden/lib.rs"
printf 'notes %s\n' "$MARKER_SPDX" > "$tmp/markattr/hidden/notes.dat"
git -C "$tmp/markattr" add -A
git -C "$tmp/markattr" commit --quiet -m "engine source marked binary"
marker_expect markattr "a committed .gitattributes marks the files binary or -diff -text" \
    hidden/lib.rs hidden/notes.dat

new_repo marknul
mkdir -p "$tmp/marknul/hidden"
printf 'fn a() {}\000\000// SPDX-License-Identifier: %s\n' "$MARKER_SPDX" > "$tmp/marknul/hidden/core.rs"
git -C "$tmp/marknul" add -A
git -C "$tmp/marknul" commit --quiet -m "engine source with NUL bytes"
marker_expect marknul "the file holds NUL bytes" hidden/core.rs

printf '\n%d passed, %d failed\n' "$passes" "$failures"
[ "$failures" -eq 0 ] || exit 1
