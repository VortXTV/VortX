#!/usr/bin/env bash
# Real player gate, URL admission and production scorer. No SwiftUI, network or user preferences.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d "$PWD/app/build/tv-source-panel.XXXXXX")
echo "Retained TV source panel fixture $out"
tv=app/SourcesTV/TVPlayerView.swift
{
  echo 'import Foundation'
  echo 'import os'
  sed -n '/^enum DebridService: /,/^\/\/ MARK: - Assertion harness/p' app/Tests/BingeSourceMemoryRaceContractTests.swift |
    sed -E 's/^final class (DebridKeys|DebridPlaybackAvailability|CommunityStreamGateway) \{/final class \1: Sendable {/; s/static var stub = StubPrefs\(\)/static let storage = OSAllocatedUnfairLock(initialState: StubPrefs()); static var stub: StubPrefs { storage.withLock { $0 } }/'
} > "$out/RankingHarnessStubs.swift"
# The accessor is test-only and shares the same file as the production task.
cp app/SourcesTV/TVPlayerSourceRanking.swift "$out/Ranking.swift"
cat >> "$out/Ranking.swift" <<'SWIFT'

extension TVPlayerSourceRanking {
    var pendingWorker: Task<Void, Never>? { work }
}
SWIFT
sed '/^ *preferredAudioLanguages: \[String\], preferences: ScorePreferences) -> Int {/a\
        PanelProbe.score()
' app/SourcesShared/StreamRanking.swift > "$out/StreamRanking.swift"
sed '/^ *func playableURL(isEpisode: Bool) -> URL? {/a\
        PanelProbe.eligibility()
' app/SourcesShared/CoreModels.swift > "$out/CoreModels.swift"
{
  sed '/^ *\/\/ PLAYER_METHODS/,$d' app/Tests/TVPlayerSourceRankingTests.swift
  sed -n '/^    private func playableURL(for stream:/,/^    }/p;
          /^    private func hasManualAlternative(in groups:/,/^    }/p;
          /^    private func clearSourceOptionCounts() {/,/^    }/p;
          /^    private func setSourceOptionCounts(/,/^    }/p;
          /^    private func refreshSourceOptionCounts() {/,/^    }/p;
          /^    private func sourcePanelScoring() /,/^    }/p' "$tv" |
    sed 's/UsenetReleaseMemory.shared.snapshot()/.empty/g; s/DebridKeys.shared.revision/keyRevision/g'
  sed '1,/^ *\/\/ PLAYER_METHODS/d' app/Tests/TVPlayerSourceRankingTests.swift
} > "$out/Host.swift"
# Count real calls, including cache hits. All provider and profile seams are inert.
[[ $(grep -c 'PanelProbe.score()' "$out/StreamRanking.swift") == 1 ]]
[[ $(grep -c 'PanelProbe.eligibility()' "$out/CoreModels.swift") == 1 ]]
grep -Fq 'if kind == .sources || kind == .quality { refreshSourceOptionCounts() }' "$tv"
grep -Fq 'if sourceRanking.isPreparing { rows.append(preparingSourcesRow) }' "$tv"
grep -Fq 'if (panelKind == .sources || panelKind == .quality) && sourceRanking.ownerExpired {' "$tv"
grep -Fq 'for group in prepared.sources' "$tv"
grep -Fq 'let opts = prepared?.quality ?? []' "$tv"
grep -Fq 'let focus = rankingFocus.refresh(' "$tv"
grep -Fq 'rankingFocus.open(' "$tv"
if sed -n '/^    private var optionRows:/,/^    private func playerSettingsRows()/p' "$tv" |
   grep -E 'StreamRanking\.(resolutionOptions|score)\('; then
  echo 'Unexpected synchronous player panel ranking' >&2
  exit 1
fi
inputs=(
  app/SourcesShared/{DetailMetaRecoveryPolicy,CatalogRowResolution,SubtitleReleaseFingerprint,UsenetStreamValidation,DiagnosticPlaybackIntegrityPolicy}.swift
  app/SourcesShared/{ProfileAddonPreferences,InstalledDebridAccess,SourceSettlementPolicy,RankingMemo,UsenetReleaseMemory}.swift
  app/SourcesShared/{SourceTitleMatch,SourceQuickFilterPolicy,SourceSearch,CloudSourceOrder,SourceSortPolicy}.swift
  app/Sources/Player/AudioLanguagePolicy.swift app/SourcesTV/TVSourcePanelPolicy.swift
  "$out/RankingHarnessStubs.swift" "$out/CoreModels.swift" "$out/StreamRanking.swift" "$out/Ranking.swift" "$out/Host.swift"
)
nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -j 1 -num-threads 1 -whole-module-optimization -O \
  -parse-as-library -warnings-as-errors "${inputs[@]}" -o "$out/panel"
"$out/panel"
