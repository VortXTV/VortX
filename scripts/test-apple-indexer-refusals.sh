#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/indexer-refusals.XXXXXX)
echo "Apple indexer refusal checks $out"
a=app/SourcesShared
# Use the real DTO decoder, the native indexer mapping, live owner guard and whole
# detached ranker. Only the account, storage and transport boundaries are synthetic.
{
  node scripts/extract-ranking-cache-fixtures.cjs "$PWD"
  sed -n '/^extension CoreStream {$/,/^}/p' "$a/CoreModels.swift"
  sed '/^@main/,$d;s/^private func /func /;s/url.flatMap(URL.init(string:))/(url ?? nzbUrl).flatMap(URL.init(string:))/' \
    app/Tests/RankingCacheConcurrencyTests.swift
  echo 'enum UsenetNodeClient {'
  sed -n '/    static let missingOnEveryProviderCode =/p' "$a/UsenetNodeClient.swift"
  echo '}'
  sed -n '/^enum UsenetLocalFailure: /,/^}/p' "$a/UsenetNodeClient.swift"
  echo '@MainActor enum NZBIndexerStore {'
  sed -n '/^    struct Scope: Sendable, Equatable {/,/^    }/p; /^    static func captureScope() -> Scope {/,/^    }/p' "$a/NZBIndexerModels.swift"
  echo '}'
  echo 'final class CoreBridge {'
  sed -n '/^    private struct NZBIndexerResultKey:/,/^    }/p; /^    @MainActor func indexerRefusalScope(/,/^    }/p; /^    private static func nzbIndexerStream(/,/^    }/p; /^    @MainActor private var activeNZBIndexerKey: /p; /^    @MainActor private var nzbIndexerResults: /p' \
    "$a/CoreBridge.swift" | sed 's/private struct NZBIndexerResultKey/struct NZBIndexerResultKey/;s/private static func nzbIndexerStream/static func nzbIndexerStream/;s/private var/var/'
  echo '}'
} > "$out/Models.swift"
nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete \
  -warnings-as-errors -j 1 -num-threads 1 -whole-module-optimization \
  -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$out/modules" \
  "$a/RankingMemo.swift" "$a/StreamRanking.swift" "$a/UsenetReleaseMemory.swift" \
  "$a/SourceTitleMatch.swift" "$a/UsenetStreamValidation.swift" "$a/UsenetIndexerRefusals.swift" "$a/SourceSettlementPolicy.swift" \
  app/Sources/Player/AudioLanguagePolicy.swift "$out/Models.swift" \
  app/Tests/AppleIndexerRefusalTests.swift -o "$out/refusals"
"$out/refusals"
