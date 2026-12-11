#!/usr/bin/env bash
# Upload private engine debug material to the private symbol vault, failing closed.
#
# Usage:
#   scripts/upload-engine-private-material.sh --repo OWNER/REPO --tag TAG [--retain-dir DIR]
#       [--daemon-unstripped FILE] [--extra FILE]... [--purge]
#
# Hardened engine slices ship stripped, so the material that symbolicates an engine frame exists only on
# the build runner: the prelocalize archives, the unstripped localized objects and the unstripped daemon.
# This script puts it in one prerelease of the private vault repository, keyed by TAG, or fails.
#
#   --retain-dir DIR           builds prelocalize.zip (every *.a under DIR) and localized-objects.zip
#                              (every vortx_ffi_localized*.o under DIR, left out when there is none),
#                              both with paths relative to DIR. Only regular files inside DIR count: a
#                              symlink is neither followed nor stored, and an unreadable directory fails
#                              the run. DIR must hold at least one archive.
#   --daemon-unstripped FILE   attaches the unstripped daemon as it is.
#   --extra FILE               attaches FILE as it is (app dSYM zips, link maps). Repeatable.
#   --purge                    empties DIR after a successful upload, and only then. Needs --retain-dir.
#                              Refused before any gh call when the path reaches DIR through a symlink,
#                              when DIR is / or is or holds the home dir, and when DIR holds a file whose
#                              bytes would not be uploaded (neither zipped above nor attached by path), so
#                              a forgotten --daemon-unstripped never deletes the only copy.
#
# Requires GH_TOKEN, a token that can write releases in REPO; without it the script exits 1 before any
# gh call, so a run never falls back to some other stored credential. Every gh call goes to github.com:
# GH_HOST, the enterprise tokens and the debug settings are dropped and the repository is named as
# github.com/OWNER/REPO, so no inherited setting sends the token or the material elsewhere or into the
# log. Before anything is created it refuses an asset at or above VORTX_VAULT_MAX_ASSET_BYTES (default
# 2147483648, the release asset limit), two assets with the same name, an asset path gh would read as a
# label or a pattern, a REPO whose visibility is not private, and a TAG that already has a release in
# REPO. Then it makes exactly one `gh release create`. The caller owns tag uniqueness: every caller's tag
# ends in -run<run_id>-a<run_attempt>, so a rerun never collides with retained material.
#
# On success stdout is exactly `vault upload: <repo> <tag> <n> assets`. Nothing else reaches stdout,
# so no name from the retain dir does either; diagnostics go to stderr. Archives built here are removed
# from the runner on every outcome.
set -euo pipefail

# A relative path resolves against the working directory, never against a CDPATH entry.
unset CDPATH
# GH_HOST picks the host for `-R OWNER/REPO` and `gh api`, the enterprise tokens authenticate other
# hosts, and the debug settings log the HTTP traffic, upload bodies included, to the job log.
unset GH_HOST GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN GH_DEBUG DEBUG

DEFAULT_MAX_ASSET_BYTES=2147483648
NOTES='private engine debug material'
HOST=github.com

fail() {
  printf 'upload-engine-private-material: %s\n' "$*" >&2
  exit 1
}

usage() {
  printf 'upload-engine-private-material: %s\n' "$*" >&2
  printf 'usage: upload-engine-private-material.sh --repo OWNER/REPO --tag TAG [--retain-dir DIR] %s\n' \
    '[--daemon-unstripped FILE] [--extra FILE]... [--purge]' >&2
  exit 2
}

repo=""
tag=""
retain_dir=""
daemon=""
purge=0
extras=()

# take_value OPTION CURRENT NEXT: the value for an option that may appear once.
take_value() {
  [ -z "$2" ] || usage "repeated $1"
  [ -n "$3" ] || usage "$1 needs a value"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo | --tag | --retain-dir | --daemon-unstripped | --extra)
      [ "$#" -ge 2 ] || usage "$1 needs a value"
      case "$1" in
        --repo) take_value "$1" "$repo" "$2"; repo="$2" ;;
        --tag) take_value "$1" "$tag" "$2"; tag="$2" ;;
        --retain-dir) take_value "$1" "$retain_dir" "$2"; retain_dir="$2" ;;
        --daemon-unstripped) take_value "$1" "$daemon" "$2"; daemon="$2" ;;
        --extra) [ -n "$2" ] || usage "--extra needs a value"; extras+=("$2") ;;
      esac
      shift 2
      ;;
    --purge) purge=1; shift ;;
    *) usage "unknown argument: $1" ;;
  esac
done

[ -n "$repo" ] || usage "--repo is required"
[ -n "$tag" ] || usage "--tag is required"
# Both reach gh after `--`, and the grammars keep an option-shaped or odd value out anyway.
[[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$ ]] || usage "--repo must be OWNER/REPO: $repo"
[[ "$tag" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || usage "--tag holds characters a vault tag never has: $tag"
[ "$purge" = 0 ] || [ -n "$retain_dir" ] || usage "--purge needs --retain-dir"

[ -n "${GH_TOKEN:-}" ] || fail "vault token missing: set GH_TOKEN to a token that can write releases in $repo"

max_bytes="${VORTX_VAULT_MAX_ASSET_BYTES:-$DEFAULT_MAX_ASSET_BYTES}"
# No leading zero: shell arithmetic would read 016 as octal.
[[ "$max_bytes" =~ ^[1-9][0-9]{0,17}$ ]] ||
  fail "VORTX_VAULT_MAX_ASSET_BYTES must be a positive whole number of bytes: '$max_bytes'"

retain_physical=""
if [ -n "$retain_dir" ]; then
  [ -d "$retain_dir" ] || fail "retain dir is not a directory: $retain_dir"
  retain_physical="$(cd -P -- "$retain_dir" && pwd -P)" || fail "cannot resolve the retain dir: $retain_dir"
  if [ "$purge" = 1 ]; then
    # Purging through a link would empty whatever it points at. The path as given must name the directory
    # itself: no symlinked component, and no '.' or '..' that walks through one.
    [ ! -L "${retain_dir%/}" ] || fail "refusing to purge a symlinked retain dir: $retain_dir"
    retain_logical="$(cd -L -- "$retain_dir" && pwd -L)" || fail "cannot resolve the retain dir: $retain_dir"
    [ "$retain_logical" = "$retain_physical" ] ||
      fail "refusing to purge a retain dir reached through a symlink: $retain_dir"
    # A root dir, or one that is or holds the home dir, is never a retain dir.
    [ "$retain_physical" != / ] || fail "refusing to purge /"
    home_physical=""
    if [ -n "${HOME:-}" ] && [ -d "$HOME" ]; then
      home_physical="$(cd -P -- "$HOME" && pwd -P)" || fail "cannot resolve the home directory"
    fi
    case "$home_physical/" in
      "$retain_physical"/*) fail "refusing to purge $retain_physical: it is or holds the home directory" ;;
    esac
  fi
fi
[ -z "$daemon" ] || [ -f "$daemon" ] || fail "unstripped daemon is not a file: $daemon"
for extra in ${extras[@]+"${extras[@]}"}; do
  [ -f "$extra" ] || fail "extra is not a file: $extra"
done
if [ -z "$retain_dir" ] && [ -z "$daemon" ] && [ "${#extras[@]}" -eq 0 ]; then
  fail "nothing to upload: give --retain-dir, --daemon-unstripped or --extra"
fi
command -v gh >/dev/null 2>&1 || fail "gh not found on PATH"

umask 077
stage="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/vortx-vault.XXXXXX")" || fail "cannot create a staging dir"
trap 'rm -rf "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# archive_retain ROOT STAGE ATTACHED...: one walk of ROOT. Zips every regular *.a into STAGE/prelocalize.zip
# and every regular vortx_ffi_localized*.o into STAGE/localized-objects.zip, with paths relative to ROOT,
# writing a zip only when something matched. Prints three counts: archives, objects, and the files left,
# those that are neither zipped, nor a symlink, nor one of the ATTACHED paths (what --purge would delete
# without uploading). A symlink is neither followed nor stored, so nothing outside ROOT is read, and an
# unreadable directory fails instead of being skipped.
archive_retain() {
  python3 -I -c '
import fnmatch, os, sys, zipfile

root, stage = sys.argv[1:3]
attached = {os.path.realpath(path) for path in sys.argv[3:]}

def refuse(error):
    raise error

archives, objects, left = [], [], 0
for base, dirs, files in os.walk(root, onerror=refuse):
    dirs.sort()
    for name in sorted(files):
        path = os.path.join(base, name)
        if os.path.islink(path):
            continue
        relative = os.path.relpath(path, root)
        if os.path.isfile(path) and fnmatch.fnmatchcase(name, "*.a"):
            archives.append(relative)
        elif os.path.isfile(path) and fnmatch.fnmatchcase(name, "vortx_ffi_localized*.o"):
            objects.append(relative)
        elif os.path.realpath(path) not in attached:
            left += 1

for found, out in ((archives, "prelocalize.zip"), (objects, "localized-objects.zip")):
    if found:
        with zipfile.ZipFile(os.path.join(stage, out), "w", zipfile.ZIP_DEFLATED) as archive:
            for relative in found:
                archive.write(os.path.join(root, relative), relative)
print(len(archives), len(objects), left)
' "$@"
}

assets=()
if [ -n "$retain_dir" ]; then
  command -v python3 >/dev/null 2>&1 || fail "python3 not found on PATH"
  attached=()
  [ -z "$daemon" ] || attached+=("$daemon")
  attached+=(${extras[@]+"${extras[@]}"})
  counts="$(archive_retain "$retain_physical" "$stage" ${attached[@]+"${attached[@]}"})" ||
    fail "could not archive the retain dir: $retain_dir"
  [[ "$counts" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]] || fail "could not archive the retain dir: $retain_dir"
  read -r archive_count object_count left_count <<< "$counts"
  [ "$archive_count" -gt 0 ] || fail "the retain dir holds no prelocalize archive (*.a): $retain_dir"
  if [ "$purge" = 1 ] && [ "$left_count" -gt 0 ]; then
    fail "refusing to purge: $left_count file(s) in the retain dir would be deleted without being uploaded;" \
      "attach them with --daemon-unstripped or --extra, or drop --purge"
  fi
  assets+=("$stage/prelocalize.zip")
  [ "$object_count" -eq 0 ] || assets+=("$stage/localized-objects.zip")
fi
[ -z "$daemon" ] || assets+=("$daemon")
assets+=(${extras[@]+"${extras[@]}"})

# Every check below runs before gh is asked anything.
names=" "
for asset in "${assets[@]}"; do
  name="$(basename "$asset")"
  # gh reads text after '#' as a display label, and GitHub rewrites other characters in asset names.
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "asset name not allowed: $name"
  # gh splits the whole argument at its first '#' and takes file patterns, so a '#' or a pattern character
  # anywhere in the path would upload some other file, or none, under another name.
  case "$asset" in
    *'#'* | *'*'* | *'?'* | *'['* | *'\'*) fail "asset path not allowed: $asset" ;;
  esac
  case "$names" in
    *" $name "*) fail "duplicate asset name: $name" ;;
  esac
  names="$names$name "
  size="$(wc -c < "$asset")" || fail "cannot measure $name"
  size=$((size + 0))
  [ "$size" -lt "$max_bytes" ] || fail "asset too large: $name ($size bytes, limit $max_bytes)"
done

export GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1
# The material carries every engine symbol, so a public or internal repository never gets it.
visibility="$(gh api --hostname "$HOST" "repos/$repo" --jq .visibility)" ||
  fail "cannot read the visibility of $repo"
[ "$visibility" = private ] || fail "vault repository is not private: $repo ($visibility)"
if gh release view -R "$HOST/$repo" -- "$tag" >/dev/null 2>&1; then
  fail "vault release exists: $tag"
fi
# gh prints the release URL on stdout; keep it on stderr so stdout stays the one vault line.
gh release create -R "$HOST/$repo" --prerelease --title "$tag" --notes "$NOTES" -- "$tag" "${assets[@]}" >&2 ||
  fail "vault upload failed: $repo $tag"

if [ "$purge" = 1 ]; then
  find "$retain_physical" -mindepth 1 -delete ||
    fail "vault upload done but the retain dir could not be emptied: $retain_dir"
fi
printf 'vault upload: %s %s %s assets\n' "$repo" "$tag" "${#assets[@]}"
