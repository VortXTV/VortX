#!/usr/bin/env bash
# Contract for scripts/tooling-reference-guard.sh: which commits and trees it refuses.
#
# Commit metadata (message, author, committer, attribution trailers) is checked only on commits a
# maintainer identity authored or committed, merge commits included; contributor commits reach main
# exactly as they were written. Tracked file content and tracked paths stay checked for everyone, and
# neither a committed .gitattributes entry, a NUL byte nor what a checkout writes to disk can make a
# file's content skip the check: without --content-at the guard reads each file's index blob as well
# as the file on disk. An unusable range is an error, never clean. The --content-at mode reads content
# and paths from one revision's whole tree and nothing else.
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

# A git without --attr-source: refuses the option the way an older git does, ignores GIT_ATTR_SOURCE
# and runs the installed git for everything else.
old_git_bin="$work/old-git-bin"
mkdir -p "$old_git_bin"
cat > "$old_git_bin/git" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in --attr-source*) echo "unknown option: \$arg" >&2; exit 129 ;; esac
done
unset GIT_ATTR_SOURCE
exec "$(command -v git)" "\$@"
EOF
chmod +x "$old_git_bin/git"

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

# run_guard_with_old_git DIR ARGS...: run_guard with the git that has no --attr-source.
run_guard_with_old_git() {
  local dir="$1"
  shift
  status=0
  out="$(cd "$dir" && PATH="$old_git_bin:$PATH" bash "$guard" "$@" 2>&1)" || status=$?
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

# expect_line LINE: the guard printed LINE as a whole line.
expect_line() {
  if ! grep -qxF -- "$1" <<<"$out"; then
    echo "the guard output has no line '$1'. Its output:"
    printf '%s\n' "$out"
    return 1
  fi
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
  # A contributor commit made in the GitHub web editor is committed by GitHub, not by us.
  printf '%s\n' "Web notes." >> "$dir/docs/grid.md"
  git -C "$dir" add docs/grid.md
  GIT_AUTHOR_NAME=someone GIT_AUTHOR_EMAIL="$CONTRIBUTOR" \
    GIT_COMMITTER_NAME=GitHub GIT_COMMITTER_EMAIL="noreply@github.com" \
    git -C "$dir" commit -q -m "Polish the grid notes with $word

Co-authored-by: $word <noreply@example.invalid>"
  run_guard "$dir" "$base..HEAD"
  expect_pass
}

# A tool that sets its own author identity on our machine still commits as us. Spec 5.10 scopes the
# check by author; the committer is read too so this stray-config leak stays caught.
case_commit_authored_by_a_non_maintainer_and_committed_by_a_maintainer_with_a_tool_trailer_fails() {
  local dir base
  dir="$(new_repo tool-author-maintainer-committer)"
  base="$(git -C "$dir" rev-parse HEAD)"
  printf '%s\n' "Demux notes." > "$dir/docs/demux.md"
  git -C "$dir" add docs/demux.md
  GIT_AUTHOR_NAME="$word agent" GIT_AUTHOR_EMAIL="agent@$word.invalid" \
    GIT_COMMITTER_NAME=mamaclapper GIT_COMMITTER_EMAIL="$MAINTAINER" \
    git -C "$dir" commit -q -m "Stop the background demux

Co-authored-by: $word <noreply@example.invalid>"
  run_guard "$dir" "$base..HEAD"
  expect_refusal 1 "TOOLING REFERENCE in commit" "ATTRIBUTION TRAILER in commit" "Stop the background demux"
  expect_silent_about "contributor commit(s) left as written"
}

# A contributor commit the owner rebases, cherry-picks or amends carries the owner as committer, so
# it is ours from then on and its metadata is checked.
case_contributor_commit_recommitted_by_a_maintainer_is_checked() {
  local dir base
  dir="$(new_repo contributor-recommitted)"
  base="$(git -C "$dir" rev-parse HEAD)"
  printf '%s\n' "Grid notes." > "$dir/docs/grid.md"
  git -C "$dir" add docs/grid.md
  GIT_AUTHOR_NAME=someone GIT_AUTHOR_EMAIL="$CONTRIBUTOR" \
    GIT_COMMITTER_NAME=MAMACLAPPER GIT_COMMITTER_EMAIL="$(printf '%s' "$MAINTAINER" | tr '[:lower:]' '[:upper:]')" \
    git -C "$dir" commit -q -m "Fix the grid with $word"
  run_guard "$dir" "$base..HEAD"
  expect_refusal 1 "TOOLING REFERENCE in commit" "Fix the grid with"
}

# A stray local config puts the word in an identity field while the message is clean.
case_maintainer_commit_with_a_tool_word_only_in_an_identity_field_fails() {
  local dir base field n=0
  for field in author-name committer-name committer-email; do
    n=$((n + 1))
    dir="$(new_repo "identity-field-$n")"
    base="$(git -C "$dir" rev-parse HEAD)"
    printf '%s\n' "Field notes." > "$dir/docs/field.md"
    git -C "$dir" add docs/field.md
    local an=mamaclapper cn=mamaclapper ce="$MAINTAINER"
    case "$field" in
      author-name) an="$word agent" ;;
      committer-name) cn="$word agent" ;;
      committer-email) ce="agent@$word.invalid" ;;
    esac
    GIT_AUTHOR_NAME="$an" GIT_AUTHOR_EMAIL="$MAINTAINER" GIT_COMMITTER_NAME="$cn" GIT_COMMITTER_EMAIL="$ce" \
      git -C "$dir" commit -q -m "Add the field notes"
    run_guard "$dir" "$base..HEAD"
    expect_refusal 1 "TOOLING REFERENCE in commit" "Add the field notes" || { echo "for the word in the $field"; return 1; }
  done
}

# Every word the guard looks for, each assembled from fragments, is refused in a maintainer message.
case_maintainer_message_check_covers_every_tool_word() {
  local dir base w count n=0
  dir="$(new_repo every-word)"
  base="$(git -C "$dir" rev-parse HEAD)"
  for w in "cla""ude" "co""dex" "anth""ropic" "open""ai" "chat""gpt" "co""pilot"; do
    n=$((n + 1))
    printf 'Note %s.\n' "$n" > "$dir/docs/word.md"
    git -C "$dir" add docs/word.md
    as "$MAINTAINER" git -C "$dir" commit -q -m "Mention $w"
  done
  run_guard "$dir" "$base..HEAD"
  expect_refusal 1 "Mention $(printf '%s' "cla""ude")" "Mention $(printf '%s' "co""dex")" \
    "Mention $(printf '%s' "anth""ropic")" "Mention $(printf '%s' "open""ai")" \
    "Mention $(printf '%s' "chat""gpt")" "Mention $(printf '%s' "co""pilot")"
  count="$(grep -c '^TOOLING REFERENCE in commit: ' <<<"$out" || true)"
  [ "$count" -eq 6 ] || { echo "expected 6 commit refusals, got $count. Its output:"; printf '%s\n' "$out"; return 1; }
}

case_an_unusable_range_fails() {
  local dir
  dir="$(new_repo unusable-range)"
  run_guard "$dir" "$ABSENT..HEAD"
  expect_refusal 2 "$ABSENT..HEAD"
  expect_silent_about "tooling-reference guard: clean"
  run_guard "$dir" "no-such-branch..HEAD"
  expect_refusal 2 "no-such-branch..HEAD"
  expect_silent_about "tooling-reference guard: clean"
  # An empty but well-formed range is still clean.
  run_guard "$dir" "HEAD..HEAD"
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
  # A pull request merged on GitHub is authored by the owner and committed by GitHub.
  GIT_AUTHOR_NAME=mamaclapper GIT_AUTHOR_EMAIL="$MAINTAINER" \
    GIT_COMMITTER_NAME=GitHub GIT_COMMITTER_EMAIL="noreply@github.com" \
    git -C "$dir" merge -q --no-ff -m "Merge pull request 7 from someone/$word-grid" feature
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

# expect_hidden_content_refused DIR BASE PATH: PATH carries the word but git classifies it as binary,
# so `git grep -I` reads it neither at the checkout nor at HEAD. The guard must still refuse it for
# the range BASE..HEAD and for --content-at HEAD, with this git and with a git that has no
# --attr-source.
expect_hidden_content_refused() {
  local dir="$1" base="$2" path="$3" runner
  [ -n "$(git -C "$dir" grep -lai -e "$word" -- "$path")" ] \
    || { echo "fixture: $path does not carry the word"; return 1; }
  if [ -n "$(git -C "$dir" grep -lIi -e "$word" -- "$path")" ] \
    || [ -n "$(git -C "$dir" grep -lIi -e "$word" HEAD -- "$path")" ]; then
    echo "fixture: git reads $path as text, so it does not hide anything"
    return 1
  fi
  if PATH="$old_git_bin:$PATH" git -C "$dir" --attr-source=HEAD check-attr diff -- "$path" >/dev/null 2>&1; then
    echo "fixture: the old git accepts --attr-source"
    return 1
  fi
  for runner in run_guard run_guard_with_old_git; do
    "$runner" "$dir" "$base..HEAD"
    expect_refusal 1 "TOOLING REFERENCE in tracked files" "$path" || { echo "range scan, $runner"; return 1; }
    "$runner" "$dir" --content-at HEAD
    expect_refusal 1 "TOOLING REFERENCE in tracked files" "$path" || { echo "--content-at, $runner"; return 1; }
  done
}

# A committed .gitattributes entry is enough to make git classify a text file as binary.
case_contributor_commit_with_a_tool_word_in_a_file_marked_binary_fails() {
  local dir base entry n=0
  for entry in binary -diff; do
    n=$((n + 1))
    dir="$(new_repo "marked-binary-$n")"
    base="$(git -C "$dir" rev-parse HEAD)"
    printf 'docs/*.md %s\n' "$entry" > "$dir/.gitattributes"
    git -C "$dir" add .gitattributes
    commit_as "$CONTRIBUTOR" "$dir" "Add setup notes" docs/setup.md "Set up with $word first."
    expect_hidden_content_refused "$dir" "$base" docs/setup.md || { echo "for the entry '$entry'"; return 1; }
  done
}

# One NUL byte is enough to make git classify a text file as binary.
case_contributor_commit_with_a_tool_word_in_a_file_with_a_nul_byte_fails() {
  local dir base
  dir="$(new_repo nul-byte)"
  base="$(git -C "$dir" rev-parse HEAD)"
  printf 'Setup notes\000\nSet up with %s first.\n' "$word" > "$dir/docs/setup.md"
  git -C "$dir" add docs/setup.md
  as "$CONTRIBUTOR" git -C "$dir" commit -q -m "Add setup notes"
  expect_hidden_content_refused "$dir" "$base" docs/setup.md
}

# expect_content_refused_everywhere DIR BASE PATH: the guard refuses PATH for the range BASE..HEAD,
# for the run without arguments and for --content-at HEAD, with this git and with a git that has no
# --attr-source.
expect_content_refused_everywhere() {
  local dir="$1" base="$2" path="$3" runner
  for runner in run_guard run_guard_with_old_git; do
    "$runner" "$dir" "$base..HEAD"
    expect_refusal 1 "TOOLING REFERENCE in tracked files" "$path" || { echo "range scan, $runner"; return 1; }
    "$runner" "$dir"
    expect_refusal 1 "TOOLING REFERENCE in tracked files" "$path" || { echo "run without arguments, $runner"; return 1; }
    "$runner" "$dir" --content-at HEAD
    expect_refusal 1 "TOOLING REFERENCE in tracked files" "$path" || { echo "--content-at, $runner"; return 1; }
  done
}

# A committed working-tree-encoding entry makes the checkout write the file in another encoding than
# the blob that is published, so the file on disk no longer carries the word the blob does. The fresh
# clone is what the pushed-ref job scans.
case_contributor_commit_with_a_tool_word_in_a_file_checked_out_in_another_encoding_fails() {
  local dir base blob clone repo
  dir="$(new_repo encoding)"
  base="$(git -C "$dir" rev-parse HEAD)"
  # The blob is plain UTF-8 text. It is staged as a blob so that adding it converts nothing.
  blob="$(printf 'Set up with %s first.\n' "$word" | git -C "$dir" hash-object -w --stdin)"
  git -C "$dir" update-index --add --cacheinfo "100644,$blob,docs/setup.md"
  printf 'docs/setup.md working-tree-encoding=UTF-16\n' > "$dir/.gitattributes"
  git -C "$dir" add .gitattributes
  as "$CONTRIBUTOR" git -C "$dir" commit -q -m "Add setup notes"
  git -C "$dir" checkout -q -- docs/setup.md
  clone="$work/encoding-clone"
  git clone -q "$dir" "$clone"
  for repo in "$dir" "$clone"; do
    [ -n "$(git -C "$repo" grep -lai -e "$word" HEAD -- docs/setup.md)" ] \
      || { echo "fixture: the blob of docs/setup.md does not carry the word in $repo"; return 1; }
    [ -z "$(git -C "$repo" grep -lai -e "$word" -- docs/setup.md)" ] \
      || { echo "fixture: the checkout of docs/setup.md carries the word in $repo, so it hides nothing"; return 1; }
    expect_content_refused_everywhere "$repo" "$base" docs/setup.md || { echo "in $repo"; return 1; }
  done
}

# Two tracked paths that differ only in letter case are one file on a case-folding filesystem, and the
# checkout keeps whichever it wrote last: here the clean one, so the file on disk does not carry the
# word the other blob does. On a case-sensitive filesystem both files are on disk.
case_contributor_commit_with_a_tool_word_in_a_path_that_collides_on_checkout_fails() {
  local dir base clean hit clone
  dir="$(new_repo collision)"
  base="$(git -C "$dir" rev-parse HEAD)"
  clean="$(printf 'Plain notes.\n' | git -C "$dir" hash-object -w --stdin)"
  hit="$(printf 'Built with %s.\n' "$word" | git -C "$dir" hash-object -w --stdin)"
  git -C "$dir" update-index --add --cacheinfo "100644,$clean,docs/notes.md"
  git -C "$dir" update-index --add --cacheinfo "100644,$hit,docs/Notes.md"
  as "$CONTRIBUTOR" git -C "$dir" commit -q -m "Add notes"
  clone="$work/collision-clone"
  git clone -q "$dir" "$clone"
  [ -n "$(git -C "$clone" grep -lai -e "$word" HEAD -- docs/Notes.md)" ] \
    || { echo "fixture: the blob of docs/Notes.md does not carry the word"; return 1; }
  if [ "$(git -C "$clone" config --bool core.ignorecase || true)" = true ]; then
    [ -z "$(git -C "$clone" grep -lai -e "$word" -- docs)" ] \
      || { echo "fixture: the case-folding checkout carries the word, so it hides nothing"; return 1; }
  fi
  expect_content_refused_everywhere "$clone" "$base" docs/Notes.md
}

case_content_at_reports_a_file_hit_at_a_given_tree_and_ignores_commit_metadata() {
  local dir base hit named clean
  dir="$(new_repo content-at)"
  base="$(git -C "$dir" rev-parse HEAD)"
  # main tracks a branch at the first clean commit, so the default upstream..HEAD range holds the
  # maintainer commits below that carry the word. --content-at must still not read them.
  git -C "$dir" branch -q upstream-base "$base"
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
  git -C "$dir" branch -q --set-upstream-to=upstream-base main

  # The fixture is live: without --content-at the default range refuses those messages.
  run_guard "$dir"
  expect_refusal 1 "TOOLING REFERENCE in commit" "Add the"

  run_guard "$dir" --content-at refs/remotes/pr/head
  expect_refusal 1 "TOOLING REFERENCE in tracked files" "docs/notes.md"
  expect_silent_about "TOOLING REFERENCE in commit"
  expect_silent_about "TOOLING REFERENCE in the branch name"

  run_guard "$dir" --content-at "$named"
  expect_refusal 1 "TOOLING REFERENCE in tracked paths" "docs/$word-notes.md"
  expect_silent_about "TOOLING REFERENCE in commit"
  expect_silent_about "TOOLING REFERENCE in the branch name"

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

# git grep on a tree searches only the current subdirectory, so --content-at must read the whole tree
# and name hits from the top wherever it was started.
case_content_at_from_a_subdirectory_reads_the_whole_tree() {
  local dir
  dir="$(new_repo content-at-subdir)"
  commit_as "$MAINTAINER" "$dir" "Add the other notes" other/b.md "Built with $word."
  commit_as "$MAINTAINER" "$dir" "Add the other path" "other/$word-path.md" "Plain notes."
  run_guard "$dir/docs" --content-at HEAD
  expect_refusal 1 "TOOLING REFERENCE in tracked files" "TOOLING REFERENCE in tracked paths"
  expect_line "    other/b.md"
  expect_line "    other/$word-path.md"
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
run_case "commit authored by a non-maintainer and committed by a maintainer with a tool trailer fails" case_commit_authored_by_a_non_maintainer_and_committed_by_a_maintainer_with_a_tool_trailer_fails
run_case "contributor commit recommitted by a maintainer is checked" case_contributor_commit_recommitted_by_a_maintainer_is_checked
run_case "maintainer commit with a tool word in the message fails" case_maintainer_commit_with_a_tool_word_in_the_message_fails
run_case "maintainer commit with a tool word only in an identity field fails" case_maintainer_commit_with_a_tool_word_only_in_an_identity_field_fails
run_case "maintainer message check covers every tool word" case_maintainer_message_check_covers_every_tool_word
run_case "maintainer commit with an attribution trailer fails" case_maintainer_commit_with_an_attribution_trailer_fails
run_case "every maintainer identity is checked in any letter case" case_every_maintainer_identity_is_checked_in_any_letter_case
run_case "commit with an empty author email is checked" case_commit_with_an_empty_author_email_is_checked
run_case "maintainer merge commit with a tool word in the message fails" case_maintainer_merge_commit_with_a_tool_word_in_the_message_fails
run_case "contributor commit adding a file containing a tool word fails" case_contributor_commit_adding_a_file_containing_a_tool_word_fails
run_case "contributor commit adding a path with a tool word fails" case_contributor_commit_adding_a_path_with_a_tool_word_fails
run_case "contributor commit with a tool word in a file marked binary fails" case_contributor_commit_with_a_tool_word_in_a_file_marked_binary_fails
run_case "contributor commit with a tool word in a file with a NUL byte fails" case_contributor_commit_with_a_tool_word_in_a_file_with_a_nul_byte_fails
run_case "contributor commit with a tool word in a file checked out in another encoding fails" case_contributor_commit_with_a_tool_word_in_a_file_checked_out_in_another_encoding_fails
run_case "contributor commit with a tool word in a path that collides on checkout fails" case_contributor_commit_with_a_tool_word_in_a_path_that_collides_on_checkout_fails
run_case "an unusable range fails" case_an_unusable_range_fails
run_case "--content-at reports a file hit at a given tree and ignores commit metadata" case_content_at_reports_a_file_hit_at_a_given_tree_and_ignores_commit_metadata
run_case "--content-at from a subdirectory reads the whole tree" case_content_at_from_a_subdirectory_reads_the_whole_tree
run_case "--content-at without a usable revision fails" case_content_at_without_a_usable_revision_fails
run_case "unknown option fails" case_unknown_option_fails

printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
