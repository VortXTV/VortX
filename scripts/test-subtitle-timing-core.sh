#!/usr/bin/env bash
# Subtitle timing core: the Apple mirror of the shared timing contract, the pure timing math, the state
# machine, the saved hand timings and the two hand tools, replayed against the shared vectors file. Whole production files; no
# app build, network, player or engine. The saved timing checks run on a private defaults file inside this
# runner's temporary build folder; the app's own saved data and the preferences folder are never touched.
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
  app/Sources/Player/SubtitleTimingScope.swift \
  app/Sources/Player/SubtitleOffsetMemory.swift \
  app/SourcesShared/SubtitleTimingMemory.swift \
  app/SourcesShared/SubtitleTimingTools.swift \
  app/Tests/SubtitleTimingMathTests.swift \
  app/Tests/SubtitleTimingStateTests.swift \
  app/Tests/SubtitleTimingMemoryTests.swift \
  app/Tests/SubtitleTimingToolsTests.swift -o "$core_dir/core"
SUBTITLE_TIMING_MEMORY_DEFAULTS="$PWD/$core_dir/memory-defaults" "$core_dir/core" "$vectors"
