#!/usr/bin/env bash
# Decide whether the source contract suites must run for the change from BASE to HEAD.
#
# Usage: scripts/source-contracts-changed.sh BASE HEAD [PATHS_FILE]
#
# Prints one line for $GITHUB_OUTPUT: run=true or run=false.
#   run=true  when BASE is empty, all zeros or not a commit in this clone (nothing to compare with, so
#             every suite runs), when .github/source-contracts-paths.txt or this script differs between
#             BASE and HEAD, or when a file PATHS_FILE selects differs between BASE and HEAD.
#   run=false otherwise.
# The list and this script always count, whatever the list says: on a pull request the list comes from
# the head commit, and one edit to it must not switch off the suites together with the check of the list.
# PATHS_FILE defaults to .github/source-contracts-paths.txt at the repository root: one git glob per
# line, '#' comments and blank lines skipped, a line starting with '!' excludes.
# Anything else (HEAD not a commit, a missing or empty list, a git failure) exits non-zero and prints no
# decision, so the caller fails instead of skipping the suites.
set -euo pipefail

fail() {
  printf 'source-contracts-changed: %s\n' "$*" >&2
  exit 2
}

[ "$#" -ge 2 ] && [ "$#" -le 3 ] || fail "usage: source-contracts-changed.sh BASE HEAD [PATHS_FILE]"
base="$1"
head="$2"
root="$(git rev-parse --show-toplevel)" || fail "not inside a git work tree"
paths_file="${3:-$root/.github/source-contracts-paths.txt}"
[ -f "$paths_file" ] && [ -r "$paths_file" ] || fail "cannot read the path list $paths_file"
head_commit="$(git rev-parse --verify --quiet "$head^{commit}")" || fail "HEAD '$head' is not a commit in this clone"

pathspecs=()
includes=0
while IFS= read -r line || [ -n "$line" ]; do
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  case "$line" in
    '' | '#'*) ;;
    '!'*)
      [ -n "${line#!}" ] || fail "an exclude line in $paths_file names no pattern"
      pathspecs+=(":(top,glob,exclude)${line#!}")
      ;;
    *)
      pathspecs+=(":(top,glob)$line")
      includes=$((includes + 1))
      ;;
  esac
done < "$paths_file"
[ "$includes" -gt 0 ] || fail "the path list $paths_file has no include pattern"

if [ -z "$base" ] || [[ "$base" =~ ^0+$ ]]; then
  echo "source-contracts-changed: no base commit; every suite runs" >&2
  echo "run=true"
  exit 0
fi
if ! base_commit="$(git rev-parse --verify --quiet "$base^{commit}")"; then
  echo "source-contracts-changed: base '$base' is not a commit in this clone; every suite runs" >&2
  echo "run=true"
  exit 0
fi

always=(":(top,literal).github/source-contracts-paths.txt" ":(top,literal)scripts/source-contracts-changed.sh")
status=0
git diff --quiet --no-ext-diff "$base_commit" "$head_commit" -- "${always[@]}" || status=$?
if [ "$status" -eq 0 ]; then
  git diff --quiet --no-ext-diff "$base_commit" "$head_commit" -- "${pathspecs[@]}" || status=$?
fi
case "$status" in
  0) decision=false ;;
  1) decision=true ;;
  *) fail "git diff $base_commit $head_commit exited $status" ;;
esac
echo "source-contracts-changed: $base_commit..$head_commit selected files changed: $decision" >&2
echo "run=$decision"
