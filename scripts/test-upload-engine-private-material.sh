#!/usr/bin/env bash
# Contract for scripts/upload-engine-private-material.sh: the fail-closed upload of private engine
# debug material (prelocalize archives, localized objects, the unstripped daemon, app dSYMs and link
# maps) to the private symbol vault.
#
# Every case runs the script with a PATH shim `gh` first on PATH. The shim logs its argv, records the
# release it was asked to create and copies the assets it was given, so no case reaches GitHub or any
# network. It answers `release view` with "not found" unless a case says the release exists, and
# `release create` succeeds unless a case says it fails. Fixture files are plain text, never engine bytes.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/scripts/upload-engine-private-material.sh"

work="$(mktemp -d "${TMPDIR:-/tmp}/upload-engine-private-material.XXXXXX")"
trap 'rm -rf "$work"' EXIT

REPO=VortXTV/vortx-symbols
TAG=engine-2ea2e0f27dd2-r1-run123-a1
NOTES='private engine debug material'
# Not a credential. The shim checks that exactly this value reached it through the environment and never
# through argv, and the token case checks that it never appears in the script's output.
TOKEN="fixture-vault-credential-$$"
TAB="$(printf '\t')"

mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'SHIM'
#!/usr/bin/env bash
# Test double for gh. Logs every call, never touches the network.
set -euo pipefail
{ printf 'gh'; printf '\t%s' "$@"; printf '\n'; } >> "$SHIM_LOG"
[ "${GH_TOKEN:-}" = "$SHIM_EXPECT_TOKEN" ] || { echo "shim: GH_TOKEN did not reach gh" >&2; exit 96; }
for arg in "$@"; do
  case "$arg" in *"$SHIM_EXPECT_TOKEN"*) echo "shim: the token was passed in argv" >&2; exit 95 ;; esac
done
if [ "${1:-}" = release ] && [ "${2:-}" = view ]; then
  if [ "${SHIM_RELEASE_EXISTS:-0}" = 1 ]; then
    echo "fixture release"
    exit 0
  fi
  echo "release not found" >&2
  exit 1
fi
if [ "${1:-}" = release ] && [ "${2:-}" = create ]; then
  shift 2
  out="$SHIM_CAPTURE"
  mkdir -p "$out/assets"
  positional=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --)
        shift
        while [ "$#" -gt 0 ]; do positional+=("$1"); shift; done
        ;;
      -R | --repo) printf '%s\n' "$2" > "$out/repo"; shift 2 ;;
      -t | --title) printf '%s\n' "$2" > "$out/title"; shift 2 ;;
      -n | --notes) printf '%s\n' "$2" > "$out/notes"; shift 2 ;;
      -p | --prerelease) : > "$out/prerelease"; shift ;;
      -*) echo "shim: unexpected release create option $1" >&2; exit 98 ;;
      *) positional+=("$1"); shift ;;
    esac
  done
  [ "${#positional[@]}" -ge 1 ] || { echo "shim: release create without a tag" >&2; exit 98; }
  printf '%s\n' "${positional[0]}" > "$out/tag"
  if [ "${SHIM_CREATE_FAIL:-0}" = 1 ]; then
    echo "HTTP 422: fixture failure" >&2
    exit 1
  fi
  index=1
  while [ "$index" -lt "${#positional[@]}" ]; do
    asset="${positional[$index]}"
    [ -f "$asset" ] || { echo "shim: asset is not a file: $asset" >&2; exit 98; }
    cp "$asset" "$out/assets/"
    index=$((index + 1))
  done
  # gh prints the release URL on stdout; the script must keep it off its own stdout.
  echo "https://github.com/fixture/fixture/releases/tag/fixture"
  exit 0
fi
echo "shim: unexpected gh call: $*" >&2
exit 97
SHIM
chmod +x "$work/bin/gh"

# begin_case NAME: a fresh directory for one case. Sets case_dir, case_tmp, log and capture.
begin_case() {
  case_dir="$work/$1"
  case_tmp="$case_dir/tmp"
  log="$case_dir/gh.log"
  capture="$case_dir/capture"
  mkdir -p "$case_dir" "$case_tmp" "$capture"
}

# make_retain DIR [objects]: a fixture retain dir laid out like app/Vendor/engine-prelocalize. With
# "objects" it also holds the stripped and unstripped localized objects of two slices.
make_retain() {
  local dir="$1" triple
  for triple in aarch64-apple-ios aarch64-apple-darwin; do
    mkdir -p "$dir/VortxEngine/$triple"
    printf 'fixture archive %s\n' "$triple" > "$dir/VortxEngine/$triple/libvortx_ffi.a"
    if [ "${2:-}" = objects ]; then
      printf 'fixture stripped object %s\n' "$triple" > "$dir/VortxEngine/$triple/vortx_ffi_localized.o"
      printf 'fixture unstripped object %s\n' "$triple" > "$dir/VortxEngine/$triple/vortx_ffi_localized.unstripped.o"
    fi
    printf 'fixture note\n' > "$dir/VortxEngine/$triple/notes.txt"
  done
  mkdir -p "$dir/StremioXCore/aarch64-apple-darwin"
  printf 'fixture core archive\n' > "$dir/StremioXCore/aarch64-apple-darwin/libstremiox_core.a"
  printf 'fixture daemon\n' > "$dir/vortx-streaming-server.unstripped"
  printf 'fixture hidden\n' > "$dir/.fixture-hidden"
}

# run_upload [NAME=VALUE | NO_GH_TOKEN]... -- ARGS...: run the script with the shim first on PATH, every
# temporary directory inside the case, and the fixture token unless GH_TOKEN=... or NO_GH_TOKEN is given.
# Credentials and settings inherited from the caller are cleared first. Sets status; output in out and err.
run_upload() {
  local settings=(
    "PATH=$work/bin:$PATH" "TMPDIR=$case_tmp" "RUNNER_TEMP=$case_tmp" "GH_CONFIG_DIR=$case_dir/gh-config"
    "SHIM_LOG=$log" "SHIM_CAPTURE=$capture" "SHIM_EXPECT_TOKEN=$TOKEN"
  )
  local token_setting="GH_TOKEN=$TOKEN"
  while [ "$1" != -- ]; do
    case "$1" in
      NO_GH_TOKEN) token_setting="" ;;
      GH_TOKEN=*) token_setting="$1" ;;
      *) settings+=("$1") ;;
    esac
    shift
  done
  shift
  [ -z "$token_setting" ] || settings+=("$token_setting")
  status=0
  env -u GH_TOKEN -u GITHUB_TOKEN -u GH_REPO -u GH_HOST -u VORTX_VAULT_MAX_ASSET_BYTES \
    "${settings[@]}" bash "$script" "$@" > "$case_dir/out" 2> "$case_dir/err" || status=$?
}

fail_case() {
  echo "$*"
  echo "stdout:"; sed 's/^/  /' "$case_dir/out" 2>/dev/null || true
  echo "stderr:"; sed 's/^/  /' "$case_dir/err" 2>/dev/null || true
  echo "gh calls:"; sed 's/^/  /' "$log" 2>/dev/null || true
  return 1
}

expect_status() {
  [ "$status" -eq "$1" ] || fail_case "expected exit $1, got $status"
}

expect_failure() {
  [ "$status" -ne 0 ] || fail_case "expected a failure, got exit 0"
}

expect_stdout() {
  local actual
  actual="$(cat "$case_dir/out")"
  [ "$actual" = "$1" ] || fail_case "expected stdout exactly '$1'"
}

expect_no_stdout() {
  [ ! -s "$case_dir/out" ] || fail_case "expected no stdout"
}

expect_stderr_has() {
  grep -qF -- "$1" "$case_dir/err" || fail_case "expected stderr to contain '$1'"
}

gh_calls() {
  if [ -f "$log" ]; then grep -c '^gh' "$log" || true; else echo 0; fi
}

expect_no_gh_call() {
  [ "$(gh_calls)" -eq 0 ] || fail_case "expected no gh call"
}

create_calls() {
  if [ -f "$log" ]; then grep -c "^gh${TAB}release${TAB}create" "$log" || true; else echo 0; fi
}

expect_no_create() {
  [ "$(create_calls)" -eq 0 ] || fail_case "expected no gh release create"
}

# The asset names the shim received, sorted, one per line.
asset_names() {
  if [ -d "$capture/assets" ]; then (cd "$capture/assets" && LC_ALL=C ls -A); fi
}

expect_assets() {
  local expected actual
  expected="$(printf '%s\n' "$@" | LC_ALL=C sort)"
  actual="$(asset_names)"
  [ "$actual" = "$expected" ] || fail_case "expected assets [$(printf '%s ' $expected)], got [$(printf '%s ' $actual)]"
}

zip_names() {
  python3 -I -c 'import sys, zipfile; print("\n".join(sorted(zipfile.ZipFile(sys.argv[1]).namelist())))' "$1"
}

expect_zip() {
  local file="$1" expected actual
  shift
  expected="$(printf '%s\n' "$@" | LC_ALL=C sort)"
  actual="$(zip_names "$file")"
  [ "$actual" = "$expected" ] || fail_case "$(basename "$file") holds [$(printf '%s ' $actual)], expected [$(printf '%s ' $expected)]"
}

expect_same_file() {
  cmp -s "$1" "$2" || fail_case "$2 does not match $1"
}

# expect_retain_intact DIR: every fixture file is still there.
expect_retain_intact() {
  local dir="$1" file
  for file in VortxEngine/aarch64-apple-ios/libvortx_ffi.a VortxEngine/aarch64-apple-darwin/libvortx_ffi.a \
    StremioXCore/aarch64-apple-darwin/libstremiox_core.a vortx-streaming-server.unstripped .fixture-hidden; do
    [ -f "$dir/$file" ] || fail_case "the retain dir lost $file"
  done
}

expect_empty_dir() {
  [ -d "$1" ] || fail_case "$1 is gone, expected an empty directory"
  [ -z "$(ls -A "$1")" ] || fail_case "$1 is not empty: $(ls -A "$1" | tr '\n' ' ')"
}

case_missing_token() {
  begin_case missing-token
  make_retain "$case_dir/retain" objects
  run_upload NO_GH_TOKEN -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain"
  expect_status 1
  expect_stderr_has "vault token missing"
  expect_no_stdout
  expect_no_gh_call
  # Set but empty is missing too.
  run_upload GH_TOKEN= -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain"
  expect_status 1
  expect_stderr_has "vault token missing"
  expect_no_gh_call
  expect_retain_intact "$case_dir/retain"
}

case_happy_path() {
  local view_line create_line
  begin_case happy
  make_retain "$case_dir/retain" objects
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" \
    --daemon-unstripped "$case_dir/retain/vortx-streaming-server.unstripped"
  expect_status 0
  expect_stdout "vault upload: $REPO $TAG 3 assets"
  [ "$(create_calls)" -eq 1 ] || fail_case "expected exactly one gh release create"
  [ "$(gh_calls)" -eq 2 ] || fail_case "expected one release view and one release create"
  view_line="$(grep -n "^gh${TAB}release${TAB}view" "$log" | cut -d: -f1)"
  create_line="$(grep -n "^gh${TAB}release${TAB}create" "$log" | cut -d: -f1)"
  [ -n "$view_line" ] && [ "$view_line" -lt "$create_line" ] || fail_case "the release must be looked up before it is created"
  grep "^gh${TAB}release${TAB}view" "$log" | grep -qF "${TAB}$TAG" || fail_case "release view must name the tag"
  grep "^gh${TAB}release${TAB}view" "$log" | grep -qF "${TAB}$REPO" || fail_case "release view must name the repo"
  [ -f "$capture/prerelease" ] || fail_case "the release must be a prerelease"
  [ "$(cat "$capture/tag")" = "$TAG" ] || fail_case "the release tag is $(cat "$capture/tag")"
  [ "$(cat "$capture/repo")" = "$REPO" ] || fail_case "the release repo is $(cat "$capture/repo")"
  [ "$(cat "$capture/title")" = "$TAG" ] || fail_case "the release title is $(cat "$capture/title")"
  [ "$(cat "$capture/notes")" = "$NOTES" ] || fail_case "the release notes are $(cat "$capture/notes")"
  expect_assets prelocalize.zip localized-objects.zip vortx-streaming-server.unstripped
  expect_zip "$capture/assets/prelocalize.zip" \
    VortxEngine/aarch64-apple-ios/libvortx_ffi.a VortxEngine/aarch64-apple-darwin/libvortx_ffi.a \
    StremioXCore/aarch64-apple-darwin/libstremiox_core.a
  expect_zip "$capture/assets/localized-objects.zip" \
    VortxEngine/aarch64-apple-ios/vortx_ffi_localized.o VortxEngine/aarch64-apple-ios/vortx_ffi_localized.unstripped.o \
    VortxEngine/aarch64-apple-darwin/vortx_ffi_localized.o VortxEngine/aarch64-apple-darwin/vortx_ffi_localized.unstripped.o
  expect_same_file "$case_dir/retain/vortx-streaming-server.unstripped" "$capture/assets/vortx-streaming-server.unstripped"
}

case_extras_attached() {
  begin_case extras
  make_retain "$case_dir/retain" objects
  mkdir -p "$case_dir/maps"
  printf 'fixture dsyms\n' > "$case_dir/VortX-v0.5.8-beta.1-0123456789ab-dSYMs.zip"
  printf 'fixture map\n' > "$case_dir/maps/VortX-arm64.map"
  printf 'fixture tv map\n' > "$case_dir/maps/VortXTV-arm64.map"
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" \
    --daemon-unstripped "$case_dir/retain/vortx-streaming-server.unstripped" \
    --extra "$case_dir/VortX-v0.5.8-beta.1-0123456789ab-dSYMs.zip" \
    --extra "$case_dir/maps/VortX-arm64.map" --extra "$case_dir/maps/VortXTV-arm64.map"
  expect_status 0
  expect_stdout "vault upload: $REPO $TAG 6 assets"
  expect_assets prelocalize.zip localized-objects.zip vortx-streaming-server.unstripped \
    VortX-v0.5.8-beta.1-0123456789ab-dSYMs.zip VortX-arm64.map VortXTV-arm64.map
  expect_same_file "$case_dir/maps/VortX-arm64.map" "$capture/assets/VortX-arm64.map"
  expect_same_file "$case_dir/VortX-v0.5.8-beta.1-0123456789ab-dSYMs.zip" \
    "$capture/assets/VortX-v0.5.8-beta.1-0123456789ab-dSYMs.zip"
}

case_extras_alone() {
  begin_case extras-alone
  printf 'fixture dsyms\n' > "$case_dir/VortX-dSYMs.zip"
  printf 'fixture map\n' > "$case_dir/VortX-arm64.map"
  run_upload -- --repo "$REPO" --tag "$TAG" --extra "$case_dir/VortX-dSYMs.zip" --extra "$case_dir/VortX-arm64.map"
  expect_status 0
  expect_stdout "vault upload: $REPO $TAG 2 assets"
  expect_assets VortX-dSYMs.zip VortX-arm64.map
  [ "$(create_calls)" -eq 1 ] || fail_case "expected exactly one gh release create"
}

case_nothing_to_upload() {
  begin_case nothing
  run_upload -- --repo "$REPO" --tag "$TAG"
  expect_status 1
  expect_stderr_has "nothing to upload"
  expect_no_stdout
  expect_no_gh_call
}

case_no_localized_objects() {
  begin_case no-objects
  make_retain "$case_dir/retain"
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" \
    --daemon-unstripped "$case_dir/retain/vortx-streaming-server.unstripped"
  expect_status 0
  expect_stdout "vault upload: $REPO $TAG 2 assets"
  expect_assets prelocalize.zip vortx-streaming-server.unstripped
}

case_existing_release() {
  begin_case existing
  make_retain "$case_dir/retain" objects
  run_upload SHIM_RELEASE_EXISTS=1 -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" --purge
  expect_status 1
  expect_stderr_has "vault release exists: $TAG"
  expect_no_stdout
  expect_no_create
  expect_retain_intact "$case_dir/retain"
}

case_oversized_asset() {
  begin_case oversized
  printf '%015d' 0 > "$case_dir/fits.map"
  printf '%016d' 0 > "$case_dir/at-limit.map"
  # At the limit is refused, before gh is asked anything.
  run_upload VORTX_VAULT_MAX_ASSET_BYTES=16 -- --repo "$REPO" --tag "$TAG" \
    --extra "$case_dir/fits.map" --extra "$case_dir/at-limit.map"
  expect_status 1
  expect_stderr_has "asset too large: at-limit.map"
  expect_no_stdout
  expect_no_create
  expect_no_gh_call
  # One byte under the limit uploads.
  run_upload VORTX_VAULT_MAX_ASSET_BYTES=16 -- --repo "$REPO" --tag "$TAG" --extra "$case_dir/fits.map"
  expect_status 0
  expect_stdout "vault upload: $REPO $TAG 1 assets"
  # A built archive is measured too.
  begin_case oversized-archive
  make_retain "$case_dir/retain" objects
  run_upload VORTX_VAULT_MAX_ASSET_BYTES=16 -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain"
  expect_status 1
  expect_stderr_has "asset too large: prelocalize.zip"
  expect_no_gh_call
  # A limit that is not a positive whole number is refused, not ignored (016 would read as octal).
  printf 'fixture map\n' > "$case_dir/VortX-arm64.map"
  for limit in 0 -1 abc 1e9 016 ' 16' '16 '; do
    run_upload "VORTX_VAULT_MAX_ASSET_BYTES=$limit" -- --repo "$REPO" --tag "$TAG" --extra "$case_dir/VortX-arm64.map"
    expect_failure
    expect_stderr_has "VORTX_VAULT_MAX_ASSET_BYTES"
    expect_no_gh_call
  done
  # Empty means the default limit.
  run_upload VORTX_VAULT_MAX_ASSET_BYTES= -- --repo "$REPO" --tag "$TAG" --extra "$case_dir/VortX-arm64.map"
  expect_status 0
  expect_stdout "vault upload: $REPO $TAG 1 assets"
}

case_retain_dir_purge() {
  # Kept without --purge.
  begin_case keep
  make_retain "$case_dir/retain" objects
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain"
  expect_status 0
  expect_retain_intact "$case_dir/retain"
  # Kept when the upload fails, even with --purge.
  begin_case purge-after-failure
  make_retain "$case_dir/retain" objects
  run_upload SHIM_CREATE_FAIL=1 -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" \
    --daemon-unstripped "$case_dir/retain/vortx-streaming-server.unstripped" --purge
  expect_failure
  expect_no_stdout
  [ "$(create_calls)" -eq 1 ] || fail_case "expected the one failed gh release create"
  expect_retain_intact "$case_dir/retain"
  # Emptied, not removed, after a successful upload with --purge.
  begin_case purge
  make_retain "$case_dir/retain" objects
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" \
    --daemon-unstripped "$case_dir/retain/vortx-streaming-server.unstripped" --purge
  expect_status 0
  expect_stdout "vault upload: $REPO $TAG 3 assets"
  expect_empty_dir "$case_dir/retain"
  # A symlinked retain dir is never purged through the link.
  begin_case purge-symlink
  make_retain "$case_dir/real" objects
  ln -s "$case_dir/real" "$case_dir/retain"
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" --purge
  expect_failure
  expect_no_gh_call
  expect_retain_intact "$case_dir/real"
}

case_stdout_names_no_retain_file() {
  local name
  begin_case quiet
  make_retain "$case_dir/retain" objects
  printf 'fixture map\n' > "$case_dir/VortX-arm64.map"
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" \
    --daemon-unstripped "$case_dir/retain/vortx-streaming-server.unstripped" --extra "$case_dir/VortX-arm64.map"
  expect_status 0
  expect_stdout "vault upload: $REPO $TAG 4 assets"
  for name in libvortx_ffi libstremiox_core vortx_ffi_localized VortxEngine StremioXCore aarch64-apple \
    vortx-streaming-server notes.txt fixture-hidden "$case_dir" https://; do
    if grep -qF -- "$name" "$case_dir/out"; then fail_case "stdout names '$name'"; fi
  done
}

case_token_never_printed() {
  begin_case token
  make_retain "$case_dir/retain" objects
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain"
  expect_status 0
  if grep -qF -- "$TOKEN" "$case_dir/out" "$case_dir/err"; then fail_case "the token reached the output"; fi
  run_upload SHIM_CREATE_FAIL=1 -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain"
  expect_failure
  if grep -qF -- "$TOKEN" "$case_dir/out" "$case_dir/err"; then fail_case "the token reached the output"; fi
  # Tracing would echo every command line, and with it whatever a later edit puts in one.
  if grep -v '^[[:space:]]*#' "$script" | grep -qE 'set -[a-zA-Z]*[xv]|xtrace|verbose|BASH_XTRACEFD'; then
    fail_case "the script must never trace its commands"
  fi
  grep -qx 'set -euo pipefail' "$script" || fail_case "the script must run with set -euo pipefail"
}

case_staging_is_removed() {
  begin_case staging
  make_retain "$case_dir/retain" objects
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain"
  expect_status 0
  expect_empty_dir "$case_tmp"
  run_upload SHIM_CREATE_FAIL=1 -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain"
  expect_failure
  expect_empty_dir "$case_tmp"
  run_upload SHIM_RELEASE_EXISTS=1 -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain"
  expect_failure
  expect_empty_dir "$case_tmp"
}

case_asset_names_refused() {
  begin_case names
  make_retain "$case_dir/retain" objects
  mkdir -p "$case_dir/a" "$case_dir/b"
  printf 'one\n' > "$case_dir/a/VortX-arm64.map"
  printf 'two\n' > "$case_dir/b/VortX-arm64.map"
  printf 'three\n' > "$case_dir/prelocalize.zip"
  printf 'four\n' > "$case_dir/label#text.map"
  printf 'five\n' > "$case_dir/with space.map"
  run_upload -- --repo "$REPO" --tag "$TAG" --extra "$case_dir/a/VortX-arm64.map" --extra "$case_dir/b/VortX-arm64.map"
  expect_status 1
  expect_stderr_has "duplicate asset name: VortX-arm64.map"
  expect_no_gh_call
  run_upload -- --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" --extra "$case_dir/prelocalize.zip"
  expect_status 1
  expect_stderr_has "duplicate asset name: prelocalize.zip"
  expect_no_gh_call
  # gh reads text after '#' as a display label, and GitHub rewrites spaces.
  run_upload -- --repo "$REPO" --tag "$TAG" --extra "$case_dir/label#text.map"
  expect_status 1
  expect_stderr_has "asset name not allowed"
  expect_no_gh_call
  run_upload -- --repo "$REPO" --tag "$TAG" --extra "$case_dir/with space.map"
  expect_status 1
  expect_stderr_has "asset name not allowed"
  expect_no_gh_call
}

case_bad_arguments_refused() {
  begin_case arguments
  make_retain "$case_dir/retain" objects
  mkdir -p "$case_dir/no-archives/VortxEngine"
  printf 'fixture\n' > "$case_dir/no-archives/VortxEngine/notes.txt"
  printf 'fixture map\n' > "$case_dir/VortX-arm64.map"
  local extra="$case_dir/VortX-arm64.map"
  refuse() {
    local label="$1"
    shift
    run_upload -- "$@"
    [ "$status" -ne 0 ] || fail_case "$label: accepted"
    # The script itself refused, not bash failing to start it.
    expect_stderr_has "upload-engine-private-material: "
    expect_no_stdout
    expect_no_gh_call
  }
  refuse "no repo" --tag "$TAG" --extra "$extra"
  refuse "no tag" --repo "$REPO" --extra "$extra"
  refuse "option-shaped repo" --repo --tag "$TAG" --extra "$extra"
  refuse "repo without owner" --repo vortx-symbols --tag "$TAG" --extra "$extra"
  refuse "option-shaped tag" --repo "$REPO" --tag --help --extra "$extra"
  refuse "tag with a space" --repo "$REPO" --tag "a b" --extra "$extra"
  refuse "repeated tag" --repo "$REPO" --tag "$TAG" --tag "$TAG" --extra "$extra"
  refuse "unknown option" --repo "$REPO" --tag "$TAG" --extra "$extra" --draft
  refuse "stray argument" --repo "$REPO" --tag "$TAG" --extra "$extra" stray
  refuse "missing option value" --repo "$REPO" --tag "$TAG" --extra
  refuse "purge without a retain dir" --repo "$REPO" --tag "$TAG" --extra "$extra" --purge
  refuse "missing retain dir" --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/absent"
  refuse "retain dir without archives" --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/no-archives"
  refuse "missing daemon" --repo "$REPO" --tag "$TAG" --retain-dir "$case_dir/retain" \
    --daemon-unstripped "$case_dir/absent.unstripped"
  refuse "missing extra" --repo "$REPO" --tag "$TAG" --extra "$case_dir/absent.map"
  refuse "directory as extra" --repo "$REPO" --tag "$TAG" --extra "$case_dir/retain"
  expect_retain_intact "$case_dir/retain"
}

passed=0
failed=0
run_case() {
  local name="$1" fn="$2" status log_file="$work/case.log"
  set +e
  ( set -e; "$fn" ) > "$log_file" 2>&1
  status=$?
  set -e
  if [ "$status" -eq 0 ]; then
    passed=$((passed + 1))
    printf 'ok    %s\n' "$name"
  else
    failed=$((failed + 1))
    printf 'FAIL  %s\n' "$name"
    sed 's/^/      /' "$log_file"
  fi
}

run_case "missing GH_TOKEN exits 1 without calling gh" case_missing_token
run_case "happy path creates one prerelease with three assets and prints the vault upload line" case_happy_path
run_case "extras are attached" case_extras_attached
run_case "extras alone upload without a retain dir" case_extras_alone
run_case "nothing to upload exits 1" case_nothing_to_upload
run_case "no localized objects means no localized-objects.zip" case_no_localized_objects
run_case "existing release is refused" case_existing_release
run_case "an oversized asset is refused before gh release create" case_oversized_asset
run_case "retain dir kept without --purge, emptied with it, and only after success" case_retain_dir_purge
run_case "stdout names no file from the retain dir" case_stdout_names_no_retain_file
run_case "the token never reaches the output and the script never traces" case_token_never_printed
run_case "staged archives are removed from the runner on every outcome" case_staging_is_removed
run_case "duplicate or unsafe asset names are refused before gh is called" case_asset_names_refused
run_case "bad arguments are refused before gh is called" case_bad_arguments_refused

printf '%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
