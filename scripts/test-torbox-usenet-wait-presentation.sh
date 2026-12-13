#!/usr/bin/env bash
# TorBox usenet wait rows: the Apple presentation (what a source row shows and says while a viewer waits for an
# uncached NZB on TorBox) replayed against the shared vectors, plus the ticket a detail screen holds for one
# explicit play. Then the presentation and the wait are type checked for tvOS, tvOS Lite, iOS and macOS, and the
# screens are checked for the wiring every platform needs. No app build, device, account or network.
# Usage: scripts/test-torbox-usenet-wait-presentation.sh [path/to/torbox-wait-row-vectors.json]
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

vectors="${1:-scripts/tests/fixtures/torbox-wait-row-vectors.json}"
[[ -f "$vectors" ]] || fail "vectors file not found: $vectors"

mkdir -p app/build
dir=$(mktemp -d app/build/torbox-wait-presentation.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"

sources=(app/SourcesShared/TorBoxUsenetWait.swift app/SourcesShared/TorBoxUsenetWaitPresentation.swift)
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -parse-as-library -swift-version 6 -strict-concurrency=complete \
  -warnings-as-errors -module-cache-path "$dir/mc" \
  "${sources[@]}" app/Tests/TorBoxUsenetWaitPresentationTests.swift -o "$dir/presentation"
"$dir/presentation" "$vectors"

check() {
  local sdk=$1 target=$2
  shift 2
  nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -module-cache-path "$dir/mc" -target "$target" "$@" "${sources[@]}"
  printf 'type-checked: %s %s\n' "$target" "$*"
}
check appletvos arm64-apple-tvos18.0
check appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
check iphoneos arm64-apple-ios16.0
check macosx arm64-apple-macos14.0

# The screens: each explicit NZB tap hands its wait to the resolver, each usenet row shows the wait under it, and
# leaving the page stops waiting without touching the TorBox job. A plain-text check, so it fails for a missing
# wire, not for wording.
wired() {
  local file=$1 needle=$2 label=$3
  grep -Fq -- "$needle" "$file" || fail "$label ($file is missing: $needle)"
  printf 'wired: %s\n' "$label"
}
tv=app/SourcesTV/DetailView.swift
ios=app/SourcesiOS/iOSDetailView.swift
wired "$tv" 'wait: torBoxWait?.wait' 'Apple TV and Lite: the explicit NZB play waits for TorBox'
wired "$tv" 'TorBoxUsenetWaitStrip(' 'Apple TV and Lite: the usenet row shows the wait'
wired "$tv" 'leaveTorBoxWaits()' 'Apple TV and Lite: leaving the page stops waiting'
wired "$tv" 'TorBoxUsenetWaitAnnouncer(' 'Apple TV and Lite: VoiceOver hears each new stage'
wired "$tv" 'torBoxWait?.wait.token.isStopped == true' 'Apple TV and Lite: nothing plays after Stop waiting'
[[ $(grep -Fc -- 'wait: torBoxWait?.wait' "$ios") -ge 2 ]] \
  || fail "iPhone, iPad and Mac: the movie row and the episode row both wait for TorBox ($ios)"
printf 'wired: %s\n' 'iPhone, iPad and Mac: the movie row and the episode row wait for TorBox'
wired "$ios" 'TorBoxUsenetWaitStrip(' 'iPhone, iPad and Mac: the usenet row shows the wait'
[[ $(grep -Fc -- 'leaveTorBoxWaits()' "$ios") -ge 2 ]] \
  || fail "iPhone, iPad and Mac: leaving the movie page or the episode page stops waiting ($ios)"
printf 'wired: %s\n' 'iPhone, iPad and Mac: leaving either page stops waiting'
wired "$ios" 'TorBoxUsenetWaitAnnouncer(' 'iPhone, iPad and Mac: VoiceOver hears each new stage'
[[ $(grep -Fc -- 'torBoxWait?.wait.token.isStopped == true' "$ios") -ge 2 ]] \
  || fail "iPhone, iPad and Mac: nothing plays after Stop waiting on the movie page or the episode page ($ios)"
printf 'wired: %s\n' 'iPhone, iPad and Mac: nothing plays after Stop waiting'
echo "TorBox wait rows: vectors replayed, ticket checked, type-checked on tvOS, tvOS Lite, iOS and macOS, screens wired"
