#!/bin/zsh
# The ink on every accent fill reads at 4.5:1 or better on the base and the bright accent (the Pinned,
# BEST and Instant pills). The Android and web halves run in their own unit suites. Compiles the
# production ThemeManager.swift for the macOS host.
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p app/build
build_dir="app/build/accent-ink.$$.${RANDOM}"
mkdir "$build_dir"
trap 'rm -rf "$build_dir"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/ThemeManager.swift app/Tests/AccentInkTests.swift -o "$build_dir/ink"
"$build_dir/ink"
