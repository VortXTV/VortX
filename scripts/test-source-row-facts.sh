#!/usr/bin/env bash
# Runs the shared source row facts fixture (test/fixtures/source-row-facts-v1.json) and the shared source list
# words and audio language vectors (test/fixtures/source-preferences-v1.json) against the real Swift ranker and
# quick filter policy. One strict Swift 6 host executable; no app build, device or network.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/source-row-facts.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"
/usr/bin/nice -n 15 node scripts/extract-ranking-cache-fixtures.cjs "$PWD" > "$dir/Fixtures.swift"
/usr/bin/nice -n 15 node scripts/extract-source-preference-parsers.cjs "$PWD" > "$dir/Parsers.swift"
/usr/bin/nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -parse-as-library -j 1 -num-threads 1 -module-cache-path "$dir/mc" -module-name SourceRowFactsHarness \
  "$dir/Fixtures.swift" \
  "$dir/Parsers.swift" \
  app/SourcesShared/RankingMemo.swift \
  app/SourcesShared/StreamRanking.swift \
  app/SourcesShared/UsenetReleaseMemory.swift \
  app/SourcesShared/SourceTitleMatch.swift \
  app/SourcesShared/UsenetStreamValidation.swift \
  app/SourcesShared/SourceSettlementPolicy.swift \
  app/SourcesShared/SourceSearch.swift \
  app/SourcesShared/SourceQuickFilterPolicy.swift \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/Tests/SourceRowFactsTests.swift \
  app/Tests/SourcePreferenceVectorTests.swift \
  -o "$dir/source-row-facts"
"$dir/source-row-facts" "$PWD/test/fixtures/source-row-facts-v1.json" "$PWD/test/fixtures/source-preferences-v1.json" \
  "${1:-$PWD/test/fixtures/source-release-evidence-v1.json}"
