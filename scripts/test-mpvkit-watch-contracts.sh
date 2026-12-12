#!/usr/bin/env bash
# Deterministic contract checks for the local-MPVKit scheduled report.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="$REPO/.github/workflows/mpvkit-watch.yml"
PROJECT="$REPO/app/project.yml"
BUILD="$REPO/scripts/build-mpvkit-dvfel.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[ -f "$WORKFLOW" ] || fail "workflow missing: $WORKFLOW"
[ -f "$PROJECT" ] || fail "project file missing: $PROJECT"
[ -f "$BUILD" ] || fail "build script missing: $BUILD"

MPVKIT_PATH=$(awk '
  /^  MPVKit:$/ { in_mpvkit = 1; next }
  in_mpvkit && /^  [^[:space:]]/ { exit }
  in_mpvkit && /^[[:space:]]+path:/ {
    sub(/^[[:space:]]*path:[[:space:]]*/, "")
    print
    exit
  }
' "$PROJECT")
[ "$MPVKIT_PATH" = "Vendor/MPVKit-DVFEL" ] || fail "expected local MPVKit-DVFEL package, found: ${MPVKIT_PATH:-none}"

PINNED=$(sed -nE 's/^MPVKIT_REF="([0-9a-f]{40})".*/\1/p' "$BUILD")
PINNED_COUNT=$(printf '%s\n' "$PINNED" | awk 'NF { count++ } END { print count + 0 }')
[ "$PINNED_COUNT" -eq 1 ] && printf '%s\n' "$PINNED" | grep -qxE '[0-9a-f]{40}' \
  || fail "build script must expose exactly one 40-character MPVKIT_REF"

grep -Fq 'permissions:' "$WORKFLOW" || fail "workflow must declare permissions"
grep -Fq 'contents: read' "$WORKFLOW" || fail "workflow must retain read-only contents access"
grep -Eq 'uses: actions/checkout@[0-9a-f]{40}' "$WORKFLOW" || fail "checkout action must be SHA-pinned"
grep -Fq 'Authoritative MPVKit base-source pin:' "$WORKFLOW" || fail "workflow must report the build-script source pin"
grep -Fq 'scripts/build-mpvkit-dvfel.sh' "$WORKFLOW" || fail "workflow must identify the authoritative build script"

if grep -Eq 'exactVersion:|issues:[[:space:]]+write|gh issue create|repos/mpvkit/MPVKit/releases' "$WORKFLOW"; then
  fail "workflow must not treat the local package as a release-version bump"
fi

echo "PASS: local MPVKit-DVFEL source-pin report contract ($PINNED)"

# --- Media-stack drift report: FFmpeg, libplacebo and mpv pins against upstream tags ---------------
# Report only: read-only token, no secrets, no write permission, no issue, and the checkout token is
# not left in git config where the upstream ls-remote calls could send it.
DRIFT="$REPO/scripts/report-media-stack-drift.sh"
[ -f "$DRIFT" ] || fail "drift report script missing: $DRIFT"
grep -Eq '^[[:space:]]+run: bash scripts/report-media-stack-drift\.sh$' "$WORKFLOW" \
  || fail "workflow must run the media-stack drift report"
grep -Eq '^[[:space:]]+persist-credentials: false$' "$WORKFLOW" \
  || fail "workflow checkout must not persist its token"
if grep -Eq 'secrets\.|:[[:space:]]*write([[:space:]]|$)|gh (issue|pr) ' "$WORKFLOW"; then
  fail "drift report must stay report-only: no secrets, write permissions, issues or pull requests"
fi

FIXTURES="$(mktemp -d)"
trap 'rm -rf "$FIXTURES"' EXIT
PLACEBO_PIN=$(sed -nE 's/^v_libplacebo_sha=([0-9a-f]{40})$/\1/p' \
  "$REPO/scripts/native-media-hosted/android/buildscripts/include/depinfo.sh")
[ -n "$PLACEBO_PIN" ] || fail "Android recipe must expose v_libplacebo_sha"
ZERO=0000000000000000000000000000000000000000
ONE=1111111111111111111111111111111111111111
# ls-remote format. Annotated libplacebo tag: the peeled ^{} line carries the commit.
mkdir -p "$FIXTURES/drift" "$FIXTURES/current"
printf '%s\trefs/tags/%s\n' "$ZERO" n9.0 "$ZERO" n9.0.2 "$ZERO" n9.0.3 "$ZERO" n9.0.10 "$ZERO" n9.1 \
  "$ZERO" n9.2-dev "$ZERO" n8.1.3 > "$FIXTURES/drift/ffmpeg.txt"
printf '%s\trefs/tags/%s\n' "$ONE" v7.387.0 "$PLACEBO_PIN" 'v7.387.0^{}' "$ZERO" v7.388.0 \
  "$ZERO" v7.389.0-rc1 > "$FIXTURES/drift/libplacebo.txt"
printf '%s\trefs/tags/%s\n' "$ZERO" v0.41.0 "$ZERO" v0.42.0 "$ZERO" v0.43.0-rc1 > "$FIXTURES/drift/mpv.txt"
printf '%s\trefs/tags/%s\n' "$ZERO" n9.0.2 "$ZERO" n8.1.3 > "$FIXTURES/current/ffmpeg.txt"
printf '%s\trefs/tags/%s\n' "$PLACEBO_PIN" v7.387.0 > "$FIXTURES/current/libplacebo.txt"
printf '%s\trefs/tags/%s\n' "$ZERO" v0.41.0 > "$FIXTURES/current/mpv.txt"

drift_out=$(MEDIA_DRIFT_TAGS_DIR="$FIXTURES/drift" bash "$DRIFT" "$REPO") \
  || fail "drift report must exit 0 when upstream is ahead of the pins"
for expected in \
  'FFmpeg n9.0.10 is newer than the Apple pin n9.0.2' \
  'FFmpeg n9.0.10 is newer than the Android pin n9.0.2' \
  'FFmpeg newest release tag: n9.1' \
  'libplacebo v7.388.0 is newer than the Apple pin v7.387.0' \
  "libplacebo Android pin ${PLACEBO_PIN:0:12} is tag v7.387.0" \
  'libplacebo v7.388.0 is newer than the Android pin v7.387.0' \
  'mpv newest release tag: v0.42.0'; do
  grep -Fq -- "$expected" <<<"$drift_out" || fail "drift report missing: $expected"
done
if grep -Eq 'n9\.2-dev|v7\.389\.0-rc1|v0\.43\.0-rc1|n8\.1\.3 is newer' <<<"$drift_out"; then
  fail "drift report must ignore pre-release tags and other FFmpeg release lines"
fi

current_out=$(MEDIA_DRIFT_TAGS_DIR="$FIXTURES/current" bash "$DRIFT" "$REPO") \
  || fail "drift report must exit 0 when the pins are current"
grep -Fq 'is newer than' <<<"$current_out" && fail "drift report flagged drift on current pins"
grep -Fq 'FFmpeg newest n9.0 point tag: n9.0.2' <<<"$current_out" \
  || fail "drift report must name the newest point tag on the pinned FFmpeg line"

# An unreachable upstream is a warning, not a failed run; an unreadable recipe pin is a failure.
rm "$FIXTURES/current/mpv.txt"
unreachable_out=$(MEDIA_DRIFT_TAGS_DIR="$FIXTURES/current" bash "$DRIFT" "$REPO" 2>&1) \
  || fail "drift report must not fail when one upstream cannot be listed"
grep -Fq '::warning::Could not list mpv tags' <<<"$unreachable_out" \
  || fail "drift report must warn when an upstream cannot be listed"
mkdir -p "$FIXTURES/repo/scripts/native-media-hosted/android/buildscripts/include"
cp "$REPO/scripts/mpvkit-dvfel.patch" "$FIXTURES/repo/scripts/"
sed '/^v_ffmpeg=/d' "$REPO/scripts/native-media-hosted/android/buildscripts/include/depinfo.sh" \
  > "$FIXTURES/repo/scripts/native-media-hosted/android/buildscripts/include/depinfo.sh"
if MEDIA_DRIFT_TAGS_DIR="$FIXTURES/drift" bash "$DRIFT" "$FIXTURES/repo" >/dev/null 2>&1; then
  fail "drift report must fail when a recipe pin cannot be read"
fi

echo "PASS: media-stack drift report contract (FFmpeg, libplacebo, mpv against both recipes)"
