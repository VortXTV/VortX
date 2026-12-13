#!/usr/bin/env bash
# Player time label: the Apple twin of the shared time label helpers (Total, Time left, Ends at, the clock and
# the hold speed pill), replayed against the shared vectors file, then type checked on the tvOS, iOS and macOS
# SDKs. Whole production file; no app build, device, player, saved data or network.
# Usage: scripts/test-player-time-label.sh [path/to/player-time-label-vectors.json]
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

vectors="${1:-scripts/tests/fixtures/player-time-label-vectors.json}"
[[ -f "$vectors" ]] || fail "vectors file not found: $vectors"

mkdir -p app/build
dir=$(mktemp -d app/build/player-time-label.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"

source=app/SourcesShared/PlayerTimeLabel.swift
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization -parse-as-library \
  -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -module-cache-path "$dir/mc" \
  "$source" app/Tests/PlayerTimeLabelTests.swift -o "$dir/core"
"$dir/core" "$vectors"

# The app targets compile the helper on every Apple platform; Lite builds it with the embedded server off.
check() {
  local sdk=$1 target=$2
  shift 2
  nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -module-cache-path "$dir/mc" -target "$target" "$@" "$source"
  printf 'type-checked: %s %s\n' "$target" "$*"
}
check appletvos arm64-apple-tvos18.0
check appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
check iphoneos arm64-apple-ios16.0
check macosx arm64-apple-macos14.0
echo "player time label: vectors replayed; type-checked on tvOS, tvOS Lite, iOS and macOS"
