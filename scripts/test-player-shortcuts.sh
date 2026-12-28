#!/usr/bin/env bash
# Isolated synthetic key lifetimes and edits. No video, connected hardware or account required.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${PLAYER_SHORTCUT_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
dir=$(mktemp -d "$root/player-shortcuts.XXXXXX")
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc" SWIFT_MODULE_CACHE_PATH="$dir/mc"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -j 1 -num-threads 1 -module-cache-path "$dir/mc" app/SourcesShared/PlayerKeyboardShortcuts.swift \
    app/SourcesShared/PlayerShortcuts.swift app/Tests/PlayerShortcutTests.swift -o "$dir/shortcuts"
"$dir/shortcuts"
python3 app/Tests/PlayerShortcutWiringTests.py
