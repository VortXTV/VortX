#!/usr/bin/env bash
# Runs the shared source search vectors (test/fixtures/source-search-v1.json) against the real Swift ranker
# facts, search matcher, sort policy, quick filter policy and remembered filters. One strict Swift 6 host
# executable; no app build, device or network.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/source-search.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"
/usr/bin/nice -n 15 node scripts/extract-ranking-cache-fixtures.cjs "$PWD" > "$dir/Fixtures.swift"
/usr/bin/nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -parse-as-library -j 1 -num-threads 1 -module-cache-path "$dir/mc" -module-name SourceSearchHarness \
  "$dir/Fixtures.swift" \
  app/SourcesShared/RankingMemo.swift \
  app/SourcesShared/StreamRanking.swift \
  app/SourcesShared/UsenetReleaseMemory.swift \
  app/SourcesShared/SourceTitleMatch.swift \
  app/SourcesShared/UsenetStreamValidation.swift \
  app/SourcesShared/SourceSettlementPolicy.swift \
  app/SourcesShared/SourceSearch.swift \
  app/SourcesShared/SourceSortPolicy.swift \
  app/SourcesShared/SourceQuickFilterPolicy.swift \
  app/SourcesShared/SourceQuickFilterMemory.swift \
  app/SourcesShared/SourceQuickFilterMemoryKeys.swift \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/Tests/SourceSearchTests.swift \
  -o "$dir/source-search"
"$dir/source-search" "$PWD/test/fixtures/source-search-v1.json"
