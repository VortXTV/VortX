#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
continuity_test_dir=$(mktemp -d app/build/continuity-tests.XXXXXX)
python3 - <<'PYTHON'
from pathlib import Path
for path, start, take, generation in [
    ("app/Sources/PlayerScreen.swift", "private func goToEpisode(", "let retainedPreparedEpisode = takePreparedEpisode(", "nextEpisodePreparationGeneration"),
    ("app/SourcesTV/TVPlayerView.swift", "private func play(episode v:", "let preparedEpisode: PreloadedEpisode?", "preloadGeneration")
]:
    text = Path(path).read_text()
    advance = text.split(start, 1)[1].split(take, 1)[0]
    assert "flight.join(" in advance and "inheritedBudget: resolutionBudget" in advance, path
    assert "if inheritedBudget == nil," in advance and "nextSourceJoin?.isWaiting != true" in advance, path
    for action in ["private func watchCredits()", "private func viewerPause(", "private func issueSeek(",
                   "private func seekBy(" if "PlayerScreen" in path else "private func seek("]:
        body = text.split(action, 1)[1].split("\n    }", 1)[0]
        assert "nextSourceJoin?.withdraw()" in body, (path, action)
    # Drag release and the TV debounce can be later than the source handoff.
    if "PlayerScreen" in path:
        start = text.split("onEditingChanged: { editing in", 1)[1].split("scrubbing = editing", 1)[0]
        assert "nextSourceJoin?.withdraw()" in start.split("if editing {", 1)[1], path
    else:
        start = text.split("private func scrubBy(", 1)[1].split("scrubbing = true", 1)[0]
        assert "nextSourceJoin?.withdraw()" in start.split("scrubOwner = owner", 1)[1], path
    eof = text.split("ScrobbleCoordinator.shared.playbackStopped(m, position: max(currentTime, suppressedResumeFloor ?? 0), duration: historyDuration", 1)[1]
    if "PlayerScreen" in path:
        assert "if stillWatchingPrompt && pendingStillWatchingEpisodeId != nil { return }" in eof.split("if sleepAtEpisodeEnd {", 1)[0], path
    else:
        assert "if stillWatching && stillWatchingPendingAdvance { return }" in eof.split("pendingBoundaryAdvanceAfterPlay = true", 1)[0], path
    phase = text.split("of: watchPartyScenePhase)", 1)[1].split("watchPartyPanelModel?.setChatForeground", 1)[0]
    assert "withdraw()" in phase and "presentStillWatching(" in phase, path
    assert "inheritedBudget ?? EpisodeResolutionBudget(" in advance and "resolutionBudget.canAdmit(" in advance, path
    assert "defer { sourceJoin?.finish() }" in text and text.count("nextSourceJoin?.cancel()") >= 3, path
    captures = text.split("let sourceJoin: EpisodeSourceJoin?", 1)[1].split("nextSourceJoin = sourceJoin", 1)[0]
    for required in (generation, "sourceOwner.isCurrent", "SeriesSourceSticky.admits(choice)",
                     "WatchedRelease.isSuccessor(", "activeLoadToken == load", "playbackSessionID ==",
                     "viewer.stillOwnsCurrentContext", "curURL == route", "sourceSwitchGeneration =="):
        assert required in captures, (path, required)
    if "SourcesTV" in path:
        manual = text.split("await EpisodeSourceCollection.collect(seriesID: m.libraryId, videoID: m.videoId,", 1)[1].split("retainEpisodeSources(", 1)[0]
        assert "refind: true" in manual, "TV manual re-find must bypass reuse"
PYTHON
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors app/SourcesShared/EpisodeSourceJoin.swift app/Tests/EpisodeSourceJoinTests.swift -o "$continuity_test_dir/episode-source-join"
"$continuity_test_dir/episode-source-join"
# Exercise both production gates. A permanent hold silently suppresses every later save.
{
  echo 'import Foundation'
  sed -n '/^struct PlaybackCompletionEvidence</,/^}$/p' app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift
  cat <<'SWIFT'
typealias PlayerLoadToken = Int
struct ProgressGate {
    struct Hold {
        var owner: Int?
        func holds(_ token: Int?) -> Bool { owner != nil && owner == token }
        func holdsProgress(for token: Int?) -> Bool { holds(token) }
    }
    struct Player { let activeLoadToken = 7 }
    struct Coordinator { let player: Player? = .init() }
    let coordinator = Coordinator()
    var completionEvidence = PlaybackCompletionEvidence<PlayerLoadToken>()
    var pendingMPVPreview = Hold(), pendingPlayerStep: Hold?
    var isCurrentLiveStream = false, isTrailer = false, appliedResume = false
    var resumeSeconds: Double?, pendingLibmpvResumeSeek: Double?
    var postFrameResumeSeekWatchdogOwner: PlayerLoadToken?
    var initialResumeLookup: Int?
SWIFT
  sed -n '/^    private var awaitingAccountResume:/,/^    }$/p' app/SourcesTV/TVPlayerView.swift
  sed -n '/^    private func holdsSeekProgress(/,/^    }$/p' app/SourcesTV/TVPlayerView.swift | sed 's/func holdsSeekProgress(/func tv(/'
  sed -n '/^    private func holdsSeekProgress(/,/^    }$/p' app/Sources/PlayerScreen.swift | sed 's/func holdsSeekProgress(/func phone(/'
  cat <<'SWIFT'
    static func check() {
        var host = ProgressGate()
        precondition(!host.tv(7) && !host.phone(7))
        host.initialResumeLookup = 1
        precondition(host.tv(7) && !host.tv(8))
        host.appliedResume = true
        precondition(!host.tv(7))
        host.initialResumeLookup = nil
        host.appliedResume = false
        precondition(!host.tv(7))
        host.resumeSeconds = 1734
        precondition(host.tv(7))
        host.appliedResume = true
        host.pendingLibmpvResumeSeek = 1734
        precondition(host.tv(7))
        host.pendingLibmpvResumeSeek = nil
        host.postFrameResumeSeekWatchdogOwner = 7
        precondition(host.tv(7) && !host.tv(8))
        host.postFrameResumeSeekWatchdogOwner = nil
        host.pendingPlayerStep = Hold(owner: 7)
        precondition(host.tv(7) && host.phone(7))
        host.pendingPlayerStep = nil
        precondition(!host.tv(7) && !host.phone(7))
        host.completionEvidence.begin(owner: 7, mountGeneration: 1)
        host.completionEvidence.recordDuration(1400, owner: 7)
        host.completionEvidence.recordPosition(400, owner: 7)
        host.completionEvidence.noteSeek(to: 1400, reason: "chapter", owner: 7, at: 10)
        precondition(host.tv(7) && host.phone(7) && !host.tv(8) && !host.phone(8))
        precondition(host.completionEvidence.takeEndSeek(owner: 7, protectedUntil: 0, now: 11))
        precondition(host.tv(7) && host.phone(7))
        host.completionEvidence.begin(owner: 7, mountGeneration: 2)
        precondition(!host.tv(7) && !host.phone(7))
        print("PASS Apple progress after a settled seek")
    }
}
ProgressGate.check()
SWIFT
} > "$continuity_test_dir/progress.swift"
xcrun swiftc -warnings-as-errors "$continuity_test_dir/progress.swift" -o "$continuity_test_dir/progress"
"$continuity_test_dir/progress"
# Mechanical extraction: execute the real Foundation-only production policy, not a copied mirror.
sed -n '/^enum ChosenReleaseContinuityPolicy {/,/^}$/p' app/SourcesShared/StreamRanking.swift > "$continuity_test_dir/ChosenReleasePolicy.swift"
xcrun swiftc -parse-as-library -warnings-as-errors "$continuity_test_dir/ChosenReleasePolicy.swift" app/Tests/ChosenReleaseContinuityTests.swift -o "$continuity_test_dir/chosen-release"
"$continuity_test_dir/chosen-release"
{
  printf '%s\n' 'import Foundation'
  sed -n '/^struct DebridProviderEvidence:/,/^}$/p; /^struct DebridProviderSnapshot:/,/^}$/p' app/SourcesShared/DebridResolver.swift
  sed -n '/^@MainActor enum EpisodeCacheWitness {/,/^}$/p' app/SourcesShared/EpisodeAudioPlayback.swift
  sed -n '/^@MainActor func iOSResolveRankedEpisodeCandidate(/,/^}$/p' app/SourcesiOS/iOSDetailView.swift
} > "$continuity_test_dir/RankedEpisodeResolver.swift"
{
  printf '%s\n' 'import Foundation' 'enum EpisodePlaybackIdentity {'
  sed -n '/^    static func resolvedEpisodeMediaURL(/,/^    }/p' app/SourcesShared/CoreModels.swift
  printf '%s\n' '}'
} > "$continuity_test_dir/EpisodeMediaURLPolicy.swift"
xcrun swiftc -parse-as-library -warnings-as-errors app/SourcesShared/SourceSettlementPolicy.swift app/SourcesShared/EpisodeResolutionBudget.swift app/SourcesShared/NextEpisodePreparationWork.swift app/SourcesShared/PreparedEpisodeRetentionPolicy.swift "$continuity_test_dir/RankedEpisodeResolver.swift" "$continuity_test_dir/EpisodeMediaURLPolicy.swift" app/Tests/RankedEpisodeResolutionTests.swift app/SourcesShared/InstalledDebridAccess.swift -o "$continuity_test_dir/episode-candidates"
"$continuity_test_dir/episode-candidates"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors app/SourcesShared/SourceSettlementPolicy.swift app/SourcesShared/EpisodeResolutionBudget.swift app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift app/Tests/EpisodeResolutionBudgetTests.swift -o "$continuity_test_dir/episode-budget"
"$continuity_test_dir/episode-budget"
xcrun swiftc -parse-as-library -warnings-as-errors app/Tests/AppleCWNextEpisodePreparationContractTests.swift -o "$continuity_test_dir/cw-preparation"
"$continuity_test_dir/cw-preparation"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift app/Tests/ResumeSeekIntentContractTests.swift -o "$continuity_test_dir/seek-intent"
"$continuity_test_dir/seek-intent"
# Episodic asset sanity: preview rejection, the automatic-pick quality floor, and their Apple player wiring.
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift app/Tests/DiagnosticPlaybackIntegrityPolicyTests.swift -o "$continuity_test_dir/integrity"
"$continuity_test_dir/integrity"
xcrun swiftc -parse-as-library -warnings-as-errors app/SourcesShared/LibraryTombstones.swift app/SourcesShared/AddonTombstones.swift app/Tests/AddonOwnerStorageTests.swift -o "$continuity_test_dir/addon-owner"
"$continuity_test_dir/addon-owner"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors app/SourcesShared/MacWindowControls.swift app/Tests/MacWindowControlsTests.swift -o "$continuity_test_dir/mac-controls"
"$continuity_test_dir/mac-controls"
