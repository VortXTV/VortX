#!/usr/bin/env bash
# Contract for scripts/source-contracts-changed.sh: which changes run the source contract suites.
#
# Every case builds its own throwaway repository with no global or system git config, runs the script
# from inside it and checks the one line it prints. A case that cannot decide must fail without
# printing a decision, so the workflow's changes job fails instead of skipping the suites.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/scripts/source-contracts-changed.sh"

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid

work="$(mktemp -d "${TMPDIR:-/tmp}/source-contracts-changed.XXXXXX")"
trap 'rm -rf "$work"' EXIT

ZERO=0000000000000000000000000000000000000000
ABSENT=1234567890abcdef1234567890abcdef12345678

# A repository with a path list and one base commit. Prints its directory.
new_repo() {
  local dir="$work/$1"
  git init -q "$dir"
  mkdir -p "$dir/.github" "$dir/app/Sources" "$dir/docs" "$dir/android/app" "$dir/scripts"
  cat > "$dir/.github/source-contracts-paths.txt" <<'LIST'
app/**
webapp/**
android/**/*.gradle.kts
scripts/*.sh
.github/source-contracts-paths.txt
LIST
  echo base > "$dir/app/Sources/Main.swift"
  echo base > "$dir/docs/BUILDING.md"
  echo base > "$dir/android/app/gradle.properties"
  git -C "$dir" add .
  git -C "$dir" commit -q -m base
  echo "$dir"
}

# Write $3 into $1/$2 and commit it.
change() {
  mkdir -p "$(dirname "$1/$2")"
  printf '%s\n' "$3" > "$1/$2"
  git -C "$1" add -- "$2"
  git -C "$1" commit -q -m "change $2"
}

# expect_decision DIR true|false BASE [PATHS_FILE]: the script, run in DIR against HEAD, prints exactly run=<value>.
expect_decision() {
  local dir="$1" expected="$2" base="$3" out status=0
  shift 3
  out="$(cd "$dir" && bash "$script" "$base" HEAD "$@")" || status=$?
  if [ "$status" -ne 0 ]; then
    echo "the script exited $status for base '$base'"
    return 1
  fi
  if [ "$out" != "run=$expected" ]; then
    echo "the script printed '$out' for base '$base', expected 'run=$expected'"
    return 1
  fi
}

# expect_refusal DIR BASE HEAD [PATHS_FILE]: the script exits non-zero and prints no decision.
expect_refusal() {
  local dir="$1" base="$2" head="$3" out status=0
  shift 3
  out="$(cd "$dir" && bash "$script" "$base" "$head" "$@" 2>/dev/null)" || status=$?
  if [ "$status" -eq 0 ]; then
    echo "the script accepted base '$base' head '$head' and printed '$out'"
    return 1
  fi
  if [ -n "$out" ]; then
    echo "the script printed '$out' although it failed"
    return 1
  fi
}

case_app_change_runs() {
  local dir base
  dir="$(new_repo app)"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" app/Sources/Main.swift changed
  expect_decision "$dir" true "$base"
}

case_docs_only_change_does_not_run() {
  local dir base
  dir="$(new_repo docs)"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" docs/BUILDING.md changed
  change "$dir" docs/new-page.md added
  expect_decision "$dir" false "$base"
}

case_zero_base_runs() {
  local dir
  dir="$(new_repo zero)"
  change "$dir" docs/BUILDING.md changed
  expect_decision "$dir" true "$ZERO"
}

case_empty_base_runs() {
  local dir
  dir="$(new_repo empty)"
  change "$dir" docs/BUILDING.md changed
  expect_decision "$dir" true ""
}

case_unknown_base_runs() {
  local dir blob
  dir="$(new_repo unknown)"
  change "$dir" docs/BUILDING.md changed
  expect_decision "$dir" true "$ABSENT"
  # An object that exists but is not a commit is not a base either.
  blob="$(git -C "$dir" rev-parse HEAD:docs/BUILDING.md)"
  expect_decision "$dir" true "$blob"
  expect_decision "$dir" true "not-a-revision"
}

case_double_star_glob_matches_a_nested_path() {
  local dir base
  dir="$(new_repo nested)"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" android/app/src/main/deep/build.gradle.kts changed
  expect_decision "$dir" true "$base"
  # Zero directories between the two halves also match.
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" android/build.gradle.kts changed
  expect_decision "$dir" true "$base"
  # The file name half still has to match.
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" android/app/gradle.properties changed
  expect_decision "$dir" false "$base"
}

case_single_star_stays_inside_one_directory() {
  local dir base
  dir="$(new_repo single)"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" scripts/sub/helper.sh changed
  expect_decision "$dir" false "$base"
  change "$dir" scripts/top.sh changed
  expect_decision "$dir" true "$base"
}

case_comment_and_blank_lines_are_ignored() {
  local dir base list
  dir="$(new_repo comments)"
  list="$work/comments.list"
  # As patterns, the blank line would match every path and the comment would match '#docs/'.
  printf '%s\n' '# Contract inputs, one git glob per line.' '' '   ' '#docs/**' '  # app/**' 'webapp/**' > "$list"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" docs/BUILDING.md changed
  change "$dir" '#docs/notes.md' changed
  change "$dir" app/Sources/Main.swift changed
  expect_decision "$dir" false "$base" "$list"
  change "$dir" webapp/src/main.ts changed
  expect_decision "$dir" true "$base" "$list"
}

case_exclude_line_keeps_a_path_out() {
  local dir base list
  dir="$(new_repo exclude)"
  list="$work/exclude.list"
  printf '%s\n' 'app/**' '!app/**/*.md' > "$list"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" app/Sources/README.md changed
  expect_decision "$dir" false "$base" "$list"
  change "$dir" app/Sources/Main.swift changed
  expect_decision "$dir" true "$base" "$list"
}

case_list_edit_that_excludes_itself_still_runs() {
  local dir base
  dir="$(new_repo selfexclude)"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" app/Sources/Main.swift changed
  # On a pull request the list comes from the head commit; this edit would switch off every suite.
  printf '%s\n' '!.github/source-contracts-paths.txt' '!app/**' >> "$dir/.github/source-contracts-paths.txt"
  git -C "$dir" commit -q -am "exclude the list and the app"
  expect_decision "$dir" true "$base"
}

case_list_edit_that_drops_its_entries_still_runs() {
  local dir base
  dir="$(new_repo droplist)"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" app/Sources/Main.swift changed
  # The new list selects neither the app nor itself.
  printf '%s\n' 'webapp/**' > "$dir/.github/source-contracts-paths.txt"
  git -C "$dir" commit -q -am "drop the app and the list from the list"
  expect_decision "$dir" true "$base"
}

case_change_to_the_deciding_script_always_runs() {
  local dir base list
  dir="$(new_repo script)"
  list="$work/script.list"
  printf '%s\n' 'webapp/**' > "$list"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" scripts/source-contracts-changed.sh 'echo run=false'
  expect_decision "$dir" true "$base" "$list"
}

case_default_list_is_read_from_the_repository_root() {
  local dir base out
  dir="$(new_repo root)"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" docs/BUILDING.md changed
  # Run from a subdirectory: the list is still the root one, and the path list itself is a trigger.
  out="$(cd "$dir/docs" && bash "$script" "$base" HEAD)"
  [ "$out" = "run=false" ] || { echo "from a subdirectory the script printed '$out'"; return 1; }
  echo 'docs/**' >> "$dir/.github/source-contracts-paths.txt"
  git -C "$dir" commit -q -am "list docs"
  out="$(cd "$dir/docs" && bash "$script" "$base" HEAD)"
  [ "$out" = "run=true" ] || { echo "a change to the list printed '$out'"; return 1; }
}

case_missing_list_fails_without_a_decision() {
  local dir base
  dir="$(new_repo missing)"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" app/Sources/Main.swift changed
  expect_refusal "$dir" "$base" HEAD "$work/no-such.list"
  git -C "$dir" rm -q .github/source-contracts-paths.txt
  git -C "$dir" commit -q -m "drop list"
  expect_refusal "$dir" "$base" HEAD
  # Even a base that would run everything does not hide a missing list.
  expect_refusal "$dir" "$ZERO" HEAD
}

case_list_without_an_include_pattern_fails_without_a_decision() {
  local dir base list
  dir="$(new_repo noinclude)"
  base="$(git -C "$dir" rev-parse HEAD)"
  change "$dir" app/Sources/Main.swift changed
  list="$work/only-comments.list"
  printf '%s\n' '# nothing' '' > "$list"
  expect_refusal "$dir" "$base" HEAD "$list"
  list="$work/only-excludes.list"
  printf '%s\n' '!docs/**' > "$list"
  expect_refusal "$dir" "$base" HEAD "$list"
}

case_head_that_is_not_a_commit_fails_without_a_decision() {
  local dir base
  dir="$(new_repo badhead)"
  base="$(git -C "$dir" rev-parse HEAD)"
  expect_refusal "$dir" "$base" "$ABSENT"
  expect_refusal "$dir" "$ZERO" "$ABSENT"
  expect_refusal "$dir" "$base" "HEAD:docs/BUILDING.md"
}

case_wrong_argument_count_fails_without_a_decision() {
  local dir out status=0
  dir="$(new_repo usage)"
  out="$(cd "$dir" && bash "$script" HEAD 2>/dev/null)" || status=$?
  [ "$status" -ne 0 ] && [ -z "$out" ] || { echo "one argument: exit $status, printed '$out'"; return 1; }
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

run_case "app change runs" case_app_change_runs
run_case "docs-only change does not run" case_docs_only_change_does_not_run
run_case "zero base runs" case_zero_base_runs
run_case "empty base runs" case_empty_base_runs
run_case "unknown base runs" case_unknown_base_runs
run_case "double-star glob matches a nested path" case_double_star_glob_matches_a_nested_path
run_case "single star stays inside one directory" case_single_star_stays_inside_one_directory
run_case "comment and blank lines are ignored" case_comment_and_blank_lines_are_ignored
run_case "exclude line keeps a path out" case_exclude_line_keeps_a_path_out
run_case "list edit that excludes itself still runs" case_list_edit_that_excludes_itself_still_runs
run_case "list edit that drops its entries still runs" case_list_edit_that_drops_its_entries_still_runs
run_case "change to the deciding script always runs" case_change_to_the_deciding_script_always_runs
run_case "default list is read from the repository root" case_default_list_is_read_from_the_repository_root
run_case "missing list fails without a decision" case_missing_list_fails_without_a_decision
run_case "list without an include pattern fails without a decision" case_list_without_an_include_pattern_fails_without_a_decision
run_case "head that is not a commit fails without a decision" case_head_that_is_not_a_commit_fails_without_a_decision
run_case "wrong argument count fails without a decision" case_wrong_argument_count_fails_without_a_decision

printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
