#!/usr/bin/env bash
# Contract for scripts/tooling-reference-guard.sh: which commits and trees it refuses.
#
# Commit metadata (message, author, committer, attribution trailers) is checked only on commits a
# maintainer identity authored, merge commits included; contributor commits reach main exactly as
# they were written. Tracked file content and tracked paths stay checked for everyone. The
# --content-at mode reads content and paths from one revision's tree and nothing else.
#
# Every case builds its own throwaway repository with no global or system git config. The words the
# guard looks for are assembled from fragments at runtime, so this file never carries one.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
guard="$repo_root/scripts/tooling-reference-guard.sh"

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

work="$(mktemp -d "${TMPDIR:-/tmp}/tooling-reference-guard.XXXXXX")"
trap 'rm -rf "$work"' EXIT

word="co""dex"
MAINTAINER="50227842+mamaclapper@users.noreply.github.com"
MAINTAINER_IDENTITIES="50227842+mamaclapper@users.noreply.github.com mamaclapper@users.noreply.github.com 41898282+github-actions[bot]@users.noreply.github.com"
CONTRIBUTOR="someone@example.invalid"
ABSENT=1234567890abcdef1234567890abcdef12345678

# A repository on branch main with one clean commit by a maintainer. Prints its directory.
new_repo() {
  local dir="$work/$1"
  git init -q -b main "$dir"
  mkdir -p "$dir/docs"
  echo base > "$dir/docs/README.md"
  git -C "$dir" add .
  as "$MAINTAINER" git -C "$dir" commit -q -m "Add the readme"
  echo "$dir"
}

# as EMAIL COMMAND...: run COMMAND with EMAIL as both author and committer.
as() {
  local email="$1"
  shift
  GIT_AUTHOR_NAME="${email%%@*}" GIT_AUTHOR_EMAIL="$email" \
    GIT_COMMITTER_NAME="${email%%@*}" GIT_COMMITTER_EMAIL="$email" "$@"
}

# commit_as EMAIL DIR MESSAGE PATH CONTENT: write CONTENT into DIR/PATH and commit it as EMAIL.
commit_as() {
  local email="$1" dir="$2" message="$3" path="$4" content="$5"
  mkdir -p "$(dirname "$dir/$path")"
  printf '%s\n' "$content" > "$dir/$path"
  git -C "$dir" add -- "$path"
  as "$email" git -C "$dir" commit -q -m "$message"
}

# run_guard DIR ARGS...: run the guard inside DIR. Sets $status and $out (stdout and stderr).
run_guard() {
  local dir="$1"
  shift
  status=0
  out="$(cd "$dir" && bash "$guard" "$@" 2>&1)" || status=$?
}

expect_pass() {
  if [ "$status" -ne 0 ]; then
    echo "the guard exited $status, expected 0. Its output:"
    printf '%s\n' "$out"
    return 1
  fi
}

# expect_refusal EXIT NEEDLE...: the guard exited EXIT and printed every NEEDLE.
expect_refusal() {
  local expected="$1" needle
  shift
  if [ "$status" -ne "$expected" ]; then
    echo "the guard exited $status, expected $expected. Its output:"
    printf '%s\n' "$out"
    return 1
  fi
  for needle in "$@"; do
    if ! grep -qF -- "$needle" <<<"$out"; then
      echo "the guard output does not mention '$needle'. Its output:"
      printf '%s\n' "$out"
      return 1
    fi
  done
}

expect_silent_about() {
  local needle="$1"
  if grep -qF -- "$needle" <<<"$out"; then
    echo "the guard output mentions '$needle'. Its output:"
    printf '%s\n' "$out"
    return 1
  fi
}

case_contributor_commit_with_a_tool_trailer_passes() {
  local dir base
  dir="$(new_repo contributor-trailer)"
  base="$(git -C "$dir" rev-parse HEAD)"
  commit_as "$CONTRIBUTOR" "$dir" "Fix the poster grid with $word

Drafted with $word.

Co-authored-by: $word <noreply@example.invalid>" docs/grid.md "Poster grid notes."
  # A contributor's tooling identity is theirs to keep as well.
  printf '%s\n' "More notes." >> "$dir/docs/grid.md"
  git -C "$dir" add docs/grid.md
  GIT_AUTHOR_NAME=someone GIT_AUTHOR_EMAIL="$CONTRIBUTOR" \
    GIT_COMMITTER_NAME="$word agent" GIT_COMMITTER_EMAIL="agent@$word.invalid" \
    git -C "$dir" commit -q -m "Generated with $word"
  run_guard "$dir" "$base..HEAD"
  expect_pass
}

case_maintainer_commit_with_a_tool_word_in_the_message_fails() {
  local dir base
  dir="$(new_repo maintainer-message)"
  base="$(git -C "$dir" rev-parse HEAD)"
  commit_as "$MAINTAINER" "$dir" "Tidy the $word notes" docs/tidy.md "Tidy notes."
  run_guard "$dir" "$base..HEAD"
  expect_refusal 1 "TOOLING REFERENCE in commit" "Tidy the"
}

case_maintainer_commit_with_an_attribution_trailer_fails() {
  local dir base
  dir="$(new_repo maintainer-trailer)"
  base="$(git -C "$dir" rev-parse HEAD)"
  commit_as "$MAINTAINER" "$dir" "Fix the poster grid

Co-authored-by: Someone <someone@example.invalid>" docs/grid.md "Poster grid notes."
  run_guard "$dir" "$base..HEAD"
  expect_refusal 1 "ATTRIBUTION TRAILER in commit" "Fix the poster grid"
}

case_every_maintainer_identity_is_checked_in_any_letter_case() {
  local dir base email upper identity n=0
  for email in $MAINTAINER_IDENTITIES; do
    upper="$(printf '%s' "$email" | tr '[:lower:]' '[:upper:]')"
    for identity in "$email" "$upper"; do
      n=$((n + 1))
      dir="$(new_repo "identity-$n")"
      base="$(git -C "$dir" rev-parse HEAD)"
      commit_as "$identity" "$dir" "Note the $word run" docs/run.md "Run notes."
      run_guard "$dir" "$base..HEAD"
      expect_refusal 1 "TOOLING REFERENCE in commit" || { echo "for author $identity"; return 1; }
    done
  done
}

case_commit_with_an_empty_author_email_is_checked() {
  local dir base
  dir="$(new_repo empty-author)"
  base="$(git -C "$dir" rev-parse HEAD)"
  printf '%s\n' "Run notes." > "$dir/docs/run.md"
  git -C "$dir" add docs/run.md
  GIT_AUTHOR_NAME=unknown GIT_AUTHOR_EMAIL="" GIT_COMMITTER_NAME=unknown GIT_COMMITTER_EMAIL="" \
    git -C "$dir" commit -q -m "Note the $word run"
  [ -z "$(git -C "$dir" log -1 --format=%ae)" ] || { echo "fixture author email is not empty"; return 1; }
  run_guard "$dir" "$base..HEAD"
  expect_refusal 1 "TOOLING REFERENCE in commit"
}

case_maintainer_merge_commit_with_a_tool_word_in_the_message_fails() {
  local dir base
  dir="$(new_repo maintainer-merge)"
  base="$(git -C "$dir" rev-parse HEAD)"
  git -C "$dir" checkout -q -b feature
  commit_as "$CONTRIBUTOR" "$dir" "Contributor grid fix

Co-authored-by: $word <noreply@example.invalid>" docs/grid.md "Poster grid notes."
  git -C "$dir" checkout -q main
  as "$MAINTAINER" git -C "$dir" merge -q --no-ff -m "Merge pull request 7 from someone/$word-grid" feature
  run_guard "$dir" "$base..HEAD"
  expect_refusal 1 "TOOLING REFERENCE in commit" "Merge pull request 7"
  # The contributor commit inside the merge is left as it was written.
  expect_silent_about "Contributor grid fix"
}

case_contributor_commit_adding_a_file_containing_a_tool_word_fails() {
  local dir base
  dir="$(new_repo contributor-content)"
  base="$(git -C "$dir" rev-parse HEAD)"
  commit_as "$CONTRIBUTOR" "$dir" "Add setup notes" docs/setup.md "Set up with $word first."
  run_guard "$dir" "$base..HEAD"
  expect_refusal 1 "TOOLING REFERENCE in tracked files" "docs/setup.md"
}

case_contributor_commit_adding_a_path_with_a_tool_word_fails() {
  local dir base
  dir="$(new_repo contributor-path)"
  base="$(git -C "$dir" rev-parse HEAD)"
  commit_as "$CONTRIBUTOR" "$dir" "Add setup notes" "docs/$word.md" "Setup notes."
  run_guard "$dir" "$base..HEAD"
  expect_refusal 1 "TOOLING REFERENCE in tracked paths" "docs/$word.md"
}

case_content_at_reports_a_file_hit_at_a_given_tree_and_ignores_commit_metadata() {
  local dir hit named clean
  dir="$(new_repo content-at)"
  # A maintainer commit whose message and tree both carry the word.
  commit_as "$MAINTAINER" "$dir" "Add the $word notes" docs/notes.md "Built with $word."
  hit="$(git -C "$dir" rev-parse HEAD)"
  git -C "$dir" rm -q docs/notes.md
  commit_as "$MAINTAINER" "$dir" "Rename the notes" "docs/$word-notes.md" "Plain notes."
  named="$(git -C "$dir" rev-parse HEAD)"
  git -C "$dir" rm -q "docs/$word-notes.md"
  as "$MAINTAINER" git -C "$dir" commit -q -m "Drop the $word notes"
  clean="$(git -C "$dir" rev-parse HEAD)"
  # The pull request scan passes a remote-tracking ref, not a sha.
  git -C "$dir" update-ref refs/remotes/pr/head "$hit"

  run_guard "$dir" --content-at refs/remotes/pr/head
  expect_refusal 1 "TOOLING REFERENCE in tracked files" "docs/notes.md"
  expect_silent_about "TOOLING REFERENCE in commit"
  expect_silent_about "TOOLING REFERENCE in the branch name"

  run_guard "$dir" --content-at "$named"
  expect_refusal 1 "TOOLING REFERENCE in tracked paths" "docs/$word-notes.md"
  expect_silent_about "TOOLING REFERENCE in commit"

  # The clean tree passes although the commit naming it carries the word and so does the branch.
  git -C "$dir" checkout -q -b "$word-branch"
  run_guard "$dir" --content-at "$clean"
  expect_pass

  # The tree comes from the revision, not from the checkout: a staged hit is not read.
  printf '%s\n' "Staged $word line." > "$dir/docs/staged.md"
  git -C "$dir" add docs/staged.md
  run_guard "$dir" --content-at "$clean"
  expect_pass
  run_guard "$dir"
  expect_refusal 1 "TOOLING REFERENCE in tracked files" "docs/staged.md"
}

case_content_at_without_a_usable_revision_fails() {
  local dir blob
  dir="$(new_repo content-at-bad)"
  blob="$(git -C "$dir" rev-parse HEAD:docs/README.md)"
  run_guard "$dir" --content-at "$ABSENT"
  expect_refusal 2 "--content-at"
  expect_silent_about "tooling-reference guard: clean"
  run_guard "$dir" --content-at "$blob"
  expect_refusal 2 "--content-at"
  expect_silent_about "tooling-reference guard: clean"
  run_guard "$dir" --content-at
  expect_refusal 2 "--content-at"
  expect_silent_about "tooling-reference guard: clean"
  run_guard "$dir" --content-at HEAD extra
  expect_refusal 2 "--content-at"
  expect_silent_about "tooling-reference guard: clean"
}

case_unknown_option_fails() {
  local dir
  dir="$(new_repo unknown-option)"
  run_guard "$dir" --content_at HEAD
  expect_refusal 2 "--content_at"
  expect_silent_about "tooling-reference guard: clean"
}

passed=0
failed=0
run_case() {
  local name="$1" fn="$2" status log="$work/case.log"
  set +e
  ( set -e; "$fn" ) > "$log" 2>&1
  status=$?
  set -e
  if [ "$status" -eq 0 ]; then
    passed=$((passed + 1))
    printf 'ok    %s\n' "$name"
  else
    failed=$((failed + 1))
    printf 'FAIL  %s\n' "$name"
    sed 's/^/      /' "$log"
  fi
}

run_case "contributor commit with a tool trailer passes" case_contributor_commit_with_a_tool_trailer_passes
run_case "maintainer commit with a tool word in the message fails" case_maintainer_commit_with_a_tool_word_in_the_message_fails
run_case "maintainer commit with an attribution trailer fails" case_maintainer_commit_with_an_attribution_trailer_fails
run_case "every maintainer identity is checked in any letter case" case_every_maintainer_identity_is_checked_in_any_letter_case
run_case "commit with an empty author email is checked" case_commit_with_an_empty_author_email_is_checked
run_case "maintainer merge commit with a tool word in the message fails" case_maintainer_merge_commit_with_a_tool_word_in_the_message_fails
run_case "contributor commit adding a file containing a tool word fails" case_contributor_commit_adding_a_file_containing_a_tool_word_fails
run_case "contributor commit adding a path with a tool word fails" case_contributor_commit_adding_a_path_with_a_tool_word_fails
run_case "--content-at reports a file hit at a given tree and ignores commit metadata" case_content_at_reports_a_file_hit_at_a_given_tree_and_ignores_commit_metadata
run_case "--content-at without a usable revision fails" case_content_at_without_a_usable_revision_fails
run_case "unknown option fails" case_unknown_option_fails

printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
