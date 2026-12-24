#!/usr/bin/env bash
# Local optimized model-to-row timing, independent of live providers and SwiftUI rendering.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(bash scripts/test-apple-source-list-lag.sh --prepare-only | sed -n 's/^Retained source-list fixture //p')
[[ -s "$out/Current.swift" ]]
echo "Source choice fixture $out"
{
  echo 'import Foundation'
  # These three collaborators are stateless. No preference writes occur in this strict Swift 6 fixture.
  sed -n '/^enum DebridService: /,/^\/\/ MARK: - Assertion harness/p' app/Tests/BingeSourceMemoryRaceContractTests.swift |
    sed -E 's/^final class (DebridKeys|DebridPlaybackAvailability|CommunityStreamGateway) \{/final class \1: Sendable {/; s/static var stub = StubPrefs\(\)/static let stub = StubPrefs()/'
} > "$out/RankingHarnessStubs.swift"
# Reuse both physical page planners, with the real ranker's parser instead of the sort-counter stub.
{
  echo 'import Foundation'
  sed -n '/^private typealias SourceRow =/,/^private final class CoreBridge {/p' "$out/Current.swift" | sed '$d'
  sed '/^ *\/\/ PRODUCTION_LIFECYCLE/,$d' app/Tests/AppleSourceChoiceTests.swift
  sed -n '/^    private var qualityWork:/,/^    }$/p' app/SourcesShared/SourceListModel.swift
  sed -n '/^    private func prepareQualityMenu(/,/^    }$/p' app/SourcesShared/SourceListModel.swift
  sed -n '/^    func beginRefresh() {/,/^    }/p' app/SourcesShared/SourceListModel.swift
  sed -n '/^    @Published private var quickFilterSession =/,/^    var groups: \[CoreStreamSourceGroup\]/p' app/SourcesShared/SourceListModel.swift | sed '$d'
  sed '1,/^ *\/\/ PRODUCTION_LIFECYCLE/d; /^ *\/\/ PRODUCTION_CAPTURE/,$d' app/Tests/AppleSourceChoiceTests.swift
  sed -n '/^ *let retainsQuickFilters =/,/^ *let includeReportedTags =/p' app/SourcesShared/SourceListModel.swift
  sed '1,/^ *\/\/ PRODUCTION_CAPTURE/d; /^ *\/\/ PRODUCTION_INDEX/,$d' app/Tests/AppleSourceChoiceTests.swift
  sed -n '/^ *let quickFilterIndex = SourceQuickFilterPolicy.Index(groups: ranked/,/^ *if quickFilterSearchTyped { quickFilterIndex.prepareSearch() }/p' \
    app/SourcesShared/SourceListModel.swift | sed 's/reportedTags: StreamRanking.flavorTags/reportedTags: probe.tags/'
  sed '1,/^ *\/\/ PRODUCTION_INDEX/d' app/Tests/AppleSourceChoiceTests.swift
} > "$out/Choice.swift"
grep -Fq 'reportedTags: probe.tags' "$out/Choice.swift"
grep -Fq 'Button { playSourceRow(stream, url, origin: origin) } label:' app/SourcesiOS/iOSDetailView.swift
grep -Fq 'Button { play(stream, sourceOrigin: origin) } label:' app/SourcesTV/DetailView.swift
grep -Fq 'stream.playableURL(isEpisode: isEpisodePlayback)' app/SourcesTV/DetailView.swift
grep -Fq 'if let url = stream.playableURL(isEpisode: isEpisode)' app/SourcesiOS/iOSDetailView.swift
nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -j 1 -num-threads 1 -whole-module-optimization -O -parse-as-library -warnings-as-errors \
  app/SourcesShared/{DetailMetaRecoveryPolicy,CatalogRowResolution,SubtitleReleaseFingerprint,UsenetStreamValidation,DiagnosticPlaybackIntegrityPolicy}.swift \
  app/SourcesShared/{ProfileAddonPreferences,InstalledDebridAccess,CoreModels,SourceSettlementPolicy,RankingMemo,StreamRanking,UsenetReleaseMemory}.swift \
  app/SourcesShared/{SourceTitleMatch,SourceQuickFilterPolicy,SourceSearch,CloudSourceOrder,SourceSortPolicy}.swift \
  app/Sources/Player/AudioLanguagePolicy.swift "$out/RankingHarnessStubs.swift" "$out/Choice.swift" -o "$out/choice"
"$out/choice"
