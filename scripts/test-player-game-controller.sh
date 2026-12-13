#!/usr/bin/env bash
# Game controllers in the Apple players: the command each controller action runs, how X, Y and Select move
# between their panels, how Apple TV drops the remote copy of a pad's Menu or Options press, and the Settings
# words (app/Tests/PlayerGameControllerTests.swift, run on the Mac). Then the wiring in the Apple TV, iPhone,
# iPad and Mac players and Settings is read as source (scripts/check-player-game-controller-wiring.mjs), the
# new Swift is type checked for Apple TV, Apple TV Lite (VORTX_NO_EMBEDDED_SERVER), iPhone and iPad, and Mac,
# and it is searched for closures Xcode 26.6 cannot type. No app build, device, controller, saved app data or
# network; the build directory is removed again when the script ends.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

mkdir -p app/build
dir=$(mktemp -d "$PWD/app/build/player-game-controller.XXXXXX")
cleanup() {
  rm -rf "$dir"
  rmdir app/build 2>/dev/null || true
}
trap cleanup EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"

table=app/SourcesShared/ControllerActionTable.swift
owners=app/SourcesShared/ControllerInputOwners.swift
input=app/SourcesShared/GameControllerInput.swift
keyboard=app/SourcesShared/PlayerKeyboardShortcuts.swift
policy=app/Sources/Player/PlayerGameController.swift
pad=app/Sources/Player/PlayerControllerPad.swift
flags=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1
  -module-cache-path "$dir/mc")

printf '%s\n' 'Player game controller: commands, panels, remote copies and Settings words on the Mac'
nice -n 15 xcrun swiftc "${flags[@]}" "$table" "$keyboard" "$policy" app/Tests/PlayerGameControllerTests.swift \
  -o "$dir/policy"
"$dir/policy"

node scripts/check-player-game-controller-wiring.mjs

# The app targets build these files on every Apple platform at its floor; Lite builds them with the embedded
# server off. The pad reader is the only new file that imports GameController.
check() {
  local sdk=$1 target=$2
  shift 2
  nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck "${flags[@]}" -target "$target" "$@" \
    "$table" "$owners" "$input" "$keyboard" "$policy" "$pad"
  printf 'type-checked: %s %s\n' "$target" "$*"
}
check appletvos arm64-apple-tvos18.0
check appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
check iphoneos arm64-apple-ios16.0
check macosx arm64-apple-macos14.0

# Xcode 26.6 rejects closures whose type it has to infer from a ternary or a nil-coalescing default.
if grep -nE '\? nil : \{|\?\? \{' "$policy" "$pad"; then fail 'untyped closure after "? nil :" or "??"'; fi
for file in "$policy" "$pad" app/Tests/PlayerGameControllerTests.swift scripts/check-player-game-controller-wiring.mjs "$0"; do
  if LC_ALL=en_US.UTF-8 grep -n $'[–—]' "$file"; then fail "an en or em dash in $file"; fi
done
printf '%s\n' 'player game controller: policy replayed; wiring read; type-checked on tvOS, tvOS Lite, iOS and macOS'
