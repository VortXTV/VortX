#!/usr/bin/env bash
# Offline only. Compile both production download decisions with in-memory transfer and resolution spies.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-app/build}
mkdir -p "$out"
out=$(mktemp -d "$out/download-choice.XXXXXX")
trap 'rm -rf "$out"' EXIT
shared=app/SourcesShared
batch=app/SourcesiOS/iOSBatchDownloadCoordinator.swift
{
  echo 'import Foundation'
  # The existing ranking fixture's service stubs are stateless here. Use immutable preferences.
  sed -n '/^enum DebridService: /,/^\/\/ MARK: - Assertion harness/p' app/Tests/BingeSourceMemoryRaceContractTests.swift |
    sed -E 's/^final class (DebridKeys|CommunityStreamGateway|DebridPlaybackAvailability) \{/final class \1: Sendable {/;s/static var stub =/static let stub =/'
  sed -n '/^struct PlaybackMeta: /,/^}/p' "$shared/StremioAccount.swift"
  sed -n '/^struct DebridFile: /,/^}/p' "$shared/DebridResolver.swift"
  echo 'enum DebridResolve {'
  sed -n '/^    private static func fileComponents(/,/^    }/p; /^    static func episodeMatches(/,/^    }/p' "$shared/DebridResolver.swift"
  echo '}'
  echo 'enum CWInstalledSource {'
  sed -n '/^    private static let labels = /p; /^    static func label(/,/^    }/p; /^    private static func readLabel(/,/^    }/p' "$shared"/AppleCWSourceResolver.swift
  echo '}'
  echo 'enum AppleCWCard {'
  sed -n '/^    static func isMovieLabel(/,/^    }/p; /^    static func permitsMediaLocation(/,/^    }/p; /^    static func withoutCodes(/,/^    }/p; /^    static func permitsMedia(/,/^    }/p' "$shared/AppleCWStart.swift"
  echo '}'
  sed '/^\/\/ MARK: - Episode source owner/,$d' "$shared/EpisodePreparationSelection.swift"
  sed -n '/^@MainActor$/,$p' app/SourcesiOS/DownloadQualityPickerView.swift
  echo '@MainActor final class Batch {'
  sed -n '/^    private struct RetryPlan {/,/^    }/p; /^    private var retryPlans:/p' "$batch"
  echo '    let currentSeriesId = "series", currentVideoId = "episode"
    enum Outcome { case queued, noSource, cancelled }
    func start(_ job: Job, _ candidates: [CoreStream], groups: [CoreStreamSourceGroup]) async -> Outcome {
        let slotPolicy = (startedAt: ProcessInfo.processInfo.systemUptime, maximumDuration: 60.0)'
  sed -n '/^        let ep = job.video.season/,/^    private func finish(/p' "$batch" | sed '$d; s/private func handleBatchDownloadStates/func handleBatchDownloadStates/'
  echo '}'
} > "$out/Choices.swift"
nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -j 1 -num-threads 1 -whole-module-optimization -parse-as-library -warnings-as-errors \
  app/Sources/Player/{AudioLanguagePolicy,StreamRequestHeaderPolicy}.swift \
  "$shared"/{ReleaseAgenda,DetailMetaRecoveryPolicy,CatalogRowResolution,SubtitleReleaseFingerprint,UsenetStreamValidation}.swift \
  "$shared"/{DiagnosticPlaybackIntegrityPolicy,ProfileAddonPreferences,InstalledDebridAccess,CoreModels}.swift \
  "$shared"/{SourceIndexContract,ReceiverURLPolicy,SourceSettlementPolicy,RankingMemo,StreamRanking,UsenetReleaseMemory,SourceTitleMatch}.swift \
  "$shared"/{NextEpisodePreparationWork,PreparedEpisodeRetentionPolicy,PreparedEpisodePickStore}.swift \
  "$shared/DownloadSourcePolicy.swift" app/SourcesiOS/BatchDownloadMirror.swift "$out/Choices.swift" app/Tests/DownloadSourceChoiceTests.swift \
  -o "$out/choices"
"$out/choices"
