#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
binge_test_dir=$(mktemp -d app/build/binge-language.XXXXXX)
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization -parse-as-library -warnings-as-errors \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/SourcesShared/SeriesSourceSticky.swift \
  app/Tests/SeriesStickyFixtureSupport.swift \
  app/Tests/BingeLanguageContinuityTests.swift -o "$binge_test_dir/choice"
"$binge_test_dir/choice"
sed -n '/^@MainActor final class EpisodeAudioHold {/,/^}/p' app/SourcesShared/EpisodeAudioPlayback.swift >"$binge_test_dir/Hold.swift"
nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  "$binge_test_dir/Hold.swift" app/Tests/EpisodeAudioHoldTests.swift -o "$binge_test_dir/hold"
"$binge_test_dir/hold"
{
  sed '/^\/\/ MARK: - Episode source owner/,$d' app/SourcesShared/EpisodePreparationSelection.swift
  sed -n '/^struct DebridFile: /,/^}/p' app/SourcesShared/DebridResolver.swift
  echo 'enum CWInstalledSource {'
  sed -n '/^    private static let labels = /p; /^    static func label(/,/^    }/p; /^    private static func readLabel(/,/^    }/p' app/SourcesShared/AppleCWSourceResolver.swift
  echo '}'
  echo 'enum AppleCWCard {'
  sed -n '/^    static func isMovieLabel(/,/^    }/p; /^    static func permitsMediaLocation(/,/^    }/p; /^    static func withoutCodes(/,/^    }/p; /^    static func permitsMedia(/,/^    }/p' app/SourcesShared/AppleCWStart.swift
  echo '}'
  echo 'enum DebridResolve {'
  sed -n '/^    private static func fileComponents(/,/^    }/p; /^    static func episodeMatches(/,/^    }/p' app/SourcesShared/DebridResolver.swift
  echo '}'
} >"$binge_test_dir/WatchedRelease.swift"
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization -parse-as-library -warnings-as-errors \
  app/SourcesShared/DetailMetaRecoveryPolicy.swift \
  app/SourcesShared/CatalogRowResolution.swift \
  app/SourcesShared/SubtitleReleaseFingerprint.swift \
  app/SourcesShared/UsenetStreamValidation.swift \
  app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift \
  app/SourcesShared/ProfileAddonPreferences.swift \
  app/SourcesShared/InstalledDebridAccess.swift \
  app/SourcesShared/CoreModels.swift \
  app/SourcesShared/SourceSettlementPolicy.swift \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/SourcesShared/RankingMemo.swift \
  app/SourcesShared/StreamRanking.swift \
  app/SourcesShared/UsenetReleaseMemory.swift \
  app/SourcesShared/SourceTitleMatch.swift \
  app/SourcesShared/NextEpisodePreparationWork.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/SourcesShared/PreparedEpisodePickStore.swift \
  app/SourcesShared/SourceIndexContract.swift \
  app/SourcesShared/ReceiverURLPolicy.swift \
  "$binge_test_dir/WatchedRelease.swift" \
  app/Tests/BingeSourceMemoryRaceContractTests.swift -o "$binge_test_dir/ranking"
"$binge_test_dir/ranking"
# Mechanical extraction: the pick diagnostics harness reuses the ranking harness's peripheral stubs verbatim.
{
  printf '%s\n' 'import Foundation'
  sed -n '/^enum DebridService: /,/^\/\/ MARK: - Assertion harness/p' app/Tests/BingeSourceMemoryRaceContractTests.swift
} > "$binge_test_dir/RankingHarnessStubs.swift"
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization -parse-as-library -warnings-as-errors \
  app/SourcesShared/DetailMetaRecoveryPolicy.swift \
  app/SourcesShared/CatalogRowResolution.swift \
  app/SourcesShared/SubtitleReleaseFingerprint.swift \
  app/SourcesShared/UsenetStreamValidation.swift \
  app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift \
  app/SourcesShared/ProfileAddonPreferences.swift \
  app/SourcesShared/InstalledDebridAccess.swift \
  app/SourcesShared/CoreModels.swift \
  app/SourcesShared/SourceSettlementPolicy.swift \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/SourcesShared/RankingMemo.swift \
  app/SourcesShared/StreamRanking.swift \
  app/SourcesShared/UsenetReleaseMemory.swift \
  app/SourcesShared/SourceTitleMatch.swift \
  app/SourcesShared/VXProbeRedaction.swift \
  app/SourcesShared/BingePickDiagnostics.swift \
  "$binge_test_dir/RankingHarnessStubs.swift" \
  app/Tests/BingePickDiagnosticsTests.swift -o "$binge_test_dir/pick-diagnostics"
"$binge_test_dir/pick-diagnostics"
nice -n 15 xcrun swiftc -frontend -parse -num-threads 1 \
  app/Sources/PlayerScreen.swift app/SourcesTV/TVPlayerView.swift \
  app/SourcesTV/DetailView.swift app/SourcesTV/RootTabView.swift \
  app/SourcesiOS/iOSDetailView.swift app/SourcesiOS/iOSBatchDownloadCoordinator.swift
