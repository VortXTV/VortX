#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/skipdb-compatible.XXXXXX)
trap 'rm -rf "$out"' EXIT
nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -j 1 -num-threads 1 -whole-module-optimization \
    -target "$(uname -m)-apple-macosx14.0" \
    app/Sources/Player/SkipSegments.swift app/SourcesShared/TheIntroDBV4.swift \
    app/SourcesShared/SkipLookupRequestOwner.swift app/Sources/Player/SkipTimestampService.swift \
    app/Tests/SkipDBCompatibleTests.swift -o "$out/checks"
result=0
"$out/checks" "$out" || result=$?
"$out/checks" "$out" reload || result=$?
exit "$result"
