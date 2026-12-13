#!/usr/bin/env bash
# Live TV memory: per-profile favourites and recents, the previous channel, typed channel numbers and reminders.
# Compiled in Swift 6 with complete concurrency checking, as the app targets are. No app build, device or network.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/live-tv-preferences.XXXXXX)
trap 'rm -rf "$dir"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/LiveGuide.swift app/SourcesShared/LiveTVPreferences.swift app/Tests/LiveTVPreferencesTests.swift \
  -o "$dir/live-tv"
"$dir/live-tv"
