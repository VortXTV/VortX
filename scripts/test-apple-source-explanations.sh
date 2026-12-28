#!/usr/bin/env bash
# Exercise production projection, ranking and playback observations with synthetic offers.
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:?Pass a dedicated scratch folder}"
mkdir -p "$out"
export CLANG_MODULE_CACHE_PATH="$out/mc" SWIFT_MODULE_CACHE_PATH="$out/mc"
node scripts/extract-ranking-cache-fixtures.cjs "$PWD" > "$out/Fixtures.swift"
inputs=(
  "$out/Fixtures.swift"
  app/SourcesShared/{RankingMemo,SourceSearch,SourcePresentationPolicy,SourceQuickFilterPolicy,StreamRanking,SourceTitleMatch,UsenetStreamValidation,UsenetReleaseMemory,SourceSettlementPolicy}.swift
  app/Sources/Player/AudioLanguagePolicy.swift
  app/Tests/SourceExplanationTests.swift
)
inputs+=(app/SourcesShared/{SourceExplanations,SourcePlaybackNotes}.swift)
for platform in Touch TV; do
  player=app/Sources/PlayerScreen.swift
  if [[ "$platform" == TV ]]; then player=app/SourcesTV/TVPlayerView.swift; fi
  generated="$out/$platform-ObservationHost.swift"
  {
    sed -n '1,/^    \/\/ CALLBACKS/p' app/Tests/SourceObservationHost.swift
    sed -n '/^    private func observeSourceStart()/,/^    private func publishAcceptedDurationSideEffectsIfNeeded(/p' "$player" | sed '$d'
    sed '1,/^    \/\/ CALLBACKS/d' app/Tests/SourceObservationHost.swift
  } | sed "s/ObservationHost/${platform}ObservationHost/g" > "$generated"
  inputs+=("$generated")
done
xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library -whole-module-optimization "${inputs[@]}" -o "$out/source-explanations"
"$out/source-explanations"
