#!/usr/bin/env bash
# Exercise the actual source model, badge catalogue, shortlist and viewer boundary with synthetic rows.
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:?Pass a dedicated scratch folder}"
mkdir -p "$out"
export CLANG_MODULE_CACHE_PATH="$out/mc" SWIFT_MODULE_CACHE_PATH="$out/mc"
node scripts/extract-ranking-cache-fixtures.cjs "$PWD" > "$out/Fixtures.swift"
sed -n '/^struct SourceOrigin: /,/^}/p' app/SourcesShared/CoreModels.swift >> "$out/Fixtures.swift"
sed -n '/^struct ServerEmbeddedTracks: /,/^}/p' app/SourcesShared/MediaServerProvider.swift >> "$out/Fixtures.swift"
for provider in MediaServerProvider PlexProvider; do
    sed -En '/^    private struct (MediaStream|Track): Decodable \{/,/^    }$/p' \
        "app/SourcesShared/$provider.swift" | sed 's/private struct/struct/' >> "$out/Fixtures.swift"
done
xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
    -parse-as-library -whole-module-optimization "$out/Fixtures.swift" \
    app/SourcesShared/{RankingMemo,SourceSearch,SourceQuickFilterPolicy,StreamRanking,SourceTitleMatch,UsenetStreamValidation,UsenetReleaseMemory,SourceSettlementPolicy}.swift \
    app/SourcesShared/{ReceiverURLPolicy,SourceBadgeRules,SourceBadgeGlyphs,SourceShortlist}.swift \
    app/Sources/Player/AudioLanguagePolicy.swift app/Tests/SourceShortlistTests.swift -o "$out/source-shortlist"
"$out/source-shortlist"
for route in SourcesiOS/iOSDetailView SourcesTV/DetailView; do
    grep -q 'SourceShortlistControl(' "app/$route.swift"
done
grep -Fq '"vortx.streams.shortlist.v1."' app/SourcesShared/SettingsBackup.swift
grep -Fq '"vortx.streams.shortlist.v1."' app/SourcesShared/DevicePlaybackMemory.swift
grep -Fq '"vortx.streams.shortlist.v1."' app/SourcesShared/Profiles.swift
echo 'PASS Apple source controls, profile purge and backup exclusions'
