#!/usr/bin/env bash
# Subtitle timing core: the Apple mirror of the shared timing contract and the pure timing math,
# replayed against the shared vectors file. Whole production files; no app build, network, player,
# engine or saved-data operation.
# Usage: scripts/test-subtitle-timing-core.sh [path/to/subtitle-timing-vectors.json]
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

vectors="${1:-scripts/tests/fixtures/subtitle-timing-vectors.json}"
[[ -f "$vectors" ]] || fail "vectors file not found: $vectors"

mkdir -p app/build
core_dir=$(mktemp -d app/build/subtitle-timing-core.XXXXXX)
trap 'rm -rf "$core_dir"' EXIT

# Only the engine reply value types (Timing, RetimedCue, RetimedFile) are taken from the query file.
# The query itself needs the private engine and is never compiled or called here.
query=app/SourcesShared/SubtitleReferenceNativeQuery.swift
marker='    private struct External:'
[[ "$(grep -cF -- "$marker" "$query")" == 1 ]] || fail "value type boundary changed in $query"
awk -v marker="$marker" 'index($0, marker) == 1 { exit } { print }' "$query" > "$core_dir/native-query-values.swift"
printf '}\n' >> "$core_dir/native-query-values.swift"

nice -n 15 xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization -parse-as-library \
  -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -module-cache-path "$core_dir/module-cache" \
  "$core_dir/native-query-values.swift" \
  app/SourcesShared/SubtitleTimingContract.swift \
  app/SourcesShared/SubtitleTimingMath.swift \
  app/SourcesShared/SubtitleTimingState.swift \
  app/Tests/SubtitleTimingMathTests.swift \
  app/Tests/SubtitleTimingStateTests.swift -o "$core_dir/core"
"$core_dir/core" "$vectors"
