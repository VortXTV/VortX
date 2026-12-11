#!/usr/bin/env bash
# Report-only drift check for the two media-stack recipes. It compares the FFmpeg, libplacebo and
# mpv pins with the newest upstream tags:
#   Apple:   scripts/mpvkit-dvfel.patch (the Package.swift pins scripts/build-mpvkit-dvfel.sh builds)
#   Android: scripts/native-media-hosted/android/buildscripts/include/depinfo.sh
# It never edits files, opens issues or fails because upstream moved. It fails only when it cannot
# read a pin it compares, so a renamed pin cannot turn the report silently empty. An upstream that
# cannot be listed is a warning.
#
# Tags come from `git ls-remote --tags` on the same public repositories the recipes clone.
# MEDIA_DRIFT_TAGS_DIR=<dir> reads <dir>/{ffmpeg,libplacebo,mpv}.txt (ls-remote output) instead,
# for the offline contract test (scripts/test-mpvkit-watch-contracts.sh).
#
# usage: report-media-stack-drift.sh [repo-root]
set -euo pipefail

REPO="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
APPLE_RECIPE="$REPO/scripts/mpvkit-dvfel.patch"
ANDROID_RECIPE="$REPO/scripts/native-media-hosted/android/buildscripts/include/depinfo.sh"
FFMPEG_URL="https://github.com/FFmpeg/FFmpeg.git"
PLACEBO_URL="https://code.videolan.org/videolan/libplacebo.git"
MPV_URL="https://github.com/mpv-player/mpv.git"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

# one_value <file> <sed -E script>: the single value the script prints, or fail.
one_value() {
  local values count
  values="$(sed -nE "$2" "$1" 2>/dev/null || true)"
  count="$(printf '%s\n' "$values" | awk 'NF { n++ } END { print n + 0 }')"
  if [ "$count" -ne 1 ]; then
    echo "Could not read exactly one pin from ${1#"$REPO"/} (found $count)." >&2
    exit 1
  fi
  printf '%s\n' "$values"
}

apple_ffmpeg="$(one_value "$APPLE_RECIPE" \
  's/^\+[[:space:]]+static let ffmpegPinnedBranch = "(n[0-9]+\.[0-9]+(\.[0-9]+)?)"$/\1/p')"
apple_placebo="$(one_value "$APPLE_RECIPE" \
  's/^\+[[:space:]]+static let placeboPinnedBranch = "(v[0-9]+\.[0-9]+\.[0-9]+)"$/\1/p')"
apple_mpv="$(one_value "$APPLE_RECIPE" \
  's/^\+[[:space:]]+static let mpvPinnedSHA = "([0-9a-f]{40})"$/\1/p')"
android_ffmpeg="n$(one_value "$ANDROID_RECIPE" 's/^v_ffmpeg=([0-9]+\.[0-9]+(\.[0-9]+)?)$/\1/p')"
android_placebo="$(one_value "$ANDROID_RECIPE" 's/^v_libplacebo_sha=([0-9a-f]{40})$/\1/p')"
android_mpv="$(one_value "$ANDROID_RECIPE" 's/^v_mpv_sha=([0-9a-f]{40})$/\1/p')"

# tag_list <name> <url>: "<commit-or-tag-sha> <tag>" lines; a peeled ^{} line replaces the tag
# object SHA with the commit it points to.
tag_list() {
  local raw
  if [ -n "${MEDIA_DRIFT_TAGS_DIR:-}" ]; then
    raw="$(cat "$MEDIA_DRIFT_TAGS_DIR/$1.txt" 2>/dev/null)" || return 1
  else
    raw="$(git ls-remote --tags "$2" 2>/dev/null)" || return 1
  fi
  printf '%s\n' "$raw" | awk '
    match($2, /^refs\/tags\//) {
      tag = substr($2, RSTART + RLENGTH)
      if (tag ~ /\^\{\}$/) { sub(/\^\{\}$/, "", tag); peeled[tag] = $1 } else { plain[tag] = $1 }
    }
    END { for (t in plain) print ((t in peeled) ? peeled[t] : plain[t]), t }'
}

# newest <regex>: newest tag (version order) matching the ERE, read from stdin. The regex goes
# through the environment because awk -v would rewrite its backslashes.
newest() { TAG_RE="$1" awk '$2 ~ ENVIRON["TAG_RE"] { print $2 }' | sort -V | tail -n 1; }
# is_newer <candidate> <pin>: true when candidate sorts after pin.
is_newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]; }
# tag_at <sha>: release tag pointing at that commit, read from stdin.
tag_at() { TAG_SHA="$1" awk '$1 == ENVIRON["TAG_SHA"] { print $2 }' | sort -V | tail -n 1; }

say() { echo "$1"; echo "- $1" >> "$SUMMARY"; }
drift() { echo "::notice::$1"; echo "- **$1**" >> "$SUMMARY"; }
unreachable() { echo "::warning::Could not list $1 tags from $2; no comparison for $1 this run."; }

echo "## Media-stack pins against upstream tags" >> "$SUMMARY"

# FFmpeg: each recipe follows one release line (n9.0 today). Report that line's newest point tag
# for each pin, and the newest release overall.
ffmpeg_line() { # <platform> <pin>
  local line point
  line="$(printf '%s\n' "$2" | sed -E 's/^(n[0-9]+\.[0-9]+).*/\1/')"
  point="$(newest "^$(printf '%s' "$line" | sed 's/\./\\./g')(\\.[0-9]+)?\$" <<<"$ffmpeg_tags")"
  say "FFmpeg newest $line point tag: ${point:-none} ($1 pin $2)"
  if [ -n "$point" ] && is_newer "$point" "$2"; then
    drift "FFmpeg $point is newer than the $1 pin $2"
  fi
}
if ffmpeg_tags="$(tag_list ffmpeg "$FFMPEG_URL")"; then
  ffmpeg_line Apple "$apple_ffmpeg"
  ffmpeg_line Android "$android_ffmpeg"
  say "FFmpeg newest release tag: $(newest '^n[0-9]+\.[0-9]+(\.[0-9]+)?$' <<<"$ffmpeg_tags")"
else
  unreachable FFmpeg "$FFMPEG_URL"
fi

# libplacebo: Apple pins a release tag; Android pins a commit, named by its tag when it has one.
if placebo_tags="$(tag_list libplacebo "$PLACEBO_URL")"; then
  placebo_newest="$(newest '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$placebo_tags")"
  android_placebo_tag="$(tag_at "$android_placebo" <<<"$placebo_tags")"
  say "libplacebo newest release tag: ${placebo_newest:-none}"
  say "libplacebo Apple pin: $apple_placebo"
  if [ -n "$android_placebo_tag" ]; then
    say "libplacebo Android pin ${android_placebo:0:12} is tag $android_placebo_tag"
  else
    say "libplacebo Android pin ${android_placebo:0:12} is not a release tag"
  fi
  if [ -n "$placebo_newest" ] && is_newer "$placebo_newest" "$apple_placebo"; then
    drift "libplacebo $placebo_newest is newer than the Apple pin $apple_placebo"
  fi
  if [ -n "$placebo_newest" ] && [ -n "$android_placebo_tag" ] \
    && is_newer "$placebo_newest" "$android_placebo_tag"; then
    drift "libplacebo $placebo_newest is newer than the Android pin $android_placebo_tag"
  fi
else
  unreachable libplacebo "$PLACEBO_URL"
fi

# mpv: both recipes pin a commit on master with carried patches, so there is no tag to compare.
# Report the newest release so a move to a tagged mpv can be planned.
if mpv_tags="$(tag_list mpv "$MPV_URL")"; then
  say "mpv newest release tag: $(newest '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$mpv_tags")"
  say "mpv pins (commits): Apple ${apple_mpv:0:12}, Android ${android_mpv:0:12}"
  [ "$apple_mpv" = "$android_mpv" ] || drift "mpv pins differ: Apple ${apple_mpv:0:12}, Android ${android_mpv:0:12}"
else
  unreachable mpv "$MPV_URL"
fi
