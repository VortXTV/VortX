#!/usr/bin/env bash
# Player time chrome: how the Apple TV, iPhone, iPad and Mac players use the shared time label helpers (the
# stored mode, clock and hold speed, Ends at at the playback rate, press and hold for speed, the Apple TV bar
# that stays while paused or while VoiceOver runs, the Apple TV label stop and scroll to seek on a Mac).
# 1. Runs the pure policies (app/Sources/Player/PlayerTimeChrome.swift) with their executable contract.
# 2. Reads the players, Settings and SettingsBackup as source to check they are wired to those policies.
# 3. Type checks the policies on the tvOS, tvOS Lite, iOS and macOS SDKs.
# No app build, device, player, saved data outside a throwaway defaults suite, or network.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

mkdir -p app/build
dir=$(mktemp -d app/build/player-time-chrome.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"

core=app/SourcesShared/PlayerTimeLabel.swift
policy=app/Sources/Player/PlayerTimeChrome.swift
[[ -f "$policy" ]] || fail "missing $policy"

nice -n 15 xcrun swiftc -j 1 -num-threads 1 -parse-as-library -swift-version 6 -strict-concurrency=complete \
  -warnings-as-errors -module-cache-path "$dir/mc" \
  "$core" "$policy" app/Tests/PlayerTimeChromeTests.swift -o "$dir/chrome"
"$dir/chrome"

node scripts/check-player-time-chrome-wiring.mjs

check() {
  local sdk=$1 target=$2
  shift 2
  nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -module-cache-path "$dir/mc" -target "$target" "$@" "$core" "$policy"
  printf 'type-checked: %s %s\n' "$target" "$*"
}
check appletvos arm64-apple-tvos18.0
check appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
check iphoneos arm64-apple-ios16.0
check macosx arm64-apple-macos14.0
echo "player time chrome: policies replayed, players and Settings wired, type-checked on tvOS, tvOS Lite, iOS and macOS"
