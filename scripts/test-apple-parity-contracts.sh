#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
build_dir="$repo_root/app/build/apple-parity-contracts"
mkdir -p "$build_dir"

swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift \
  app/Tests/DeferredResumeSeekReconciliationPolicyTests.swift -o "$build_dir/deferred-resume"
"$build_dir/deferred-resume"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/TVDeferredResumeRecoveryWiringContractTests.swift -o "$build_dir/deferred-resume-wiring"
"$build_dir/deferred-resume-wiring" "$repo_root"

swiftc -strict-concurrency=complete -warnings-as-errors \
  app/Sources/Player/SkipSegments.swift app/Tests/AutoSkipCountdownPolicyTests.swift \
  -o "$build_dir/auto-skip-policy"
"$build_dir/auto-skip-policy"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/AutoSkipCountdownWiringContractTests.swift -o "$build_dir/auto-skip-wiring"
"$build_dir/auto-skip-wiring"
swiftc -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/ContinueWatchingPreferences.swift \
  app/SourcesShared/TraktArtworkPolicy.swift app/SourcesShared/TraktContinueWatchingFold.swift \
  app/Tests/TraktArtworkPolicyTests.swift -o "$build_dir/trakt-artwork"
"$build_dir/trakt-artwork"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/ContinueWatchingPreferences.swift \
  app/SourcesShared/TraktArtworkPolicy.swift app/SourcesShared/TraktContinueWatchingFold.swift \
  app/Tests/TraktContinueWatchingFoldTests.swift -o "$build_dir/trakt-history-fold"
"$build_dir/trakt-history-fold"
swiftc -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/TopShelfSnapshot.swift app/Tests/TopShelfSnapshotTests.swift \
  -o "$build_dir/top-shelf"
"$build_dir/top-shelf"
swiftc -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/TopShelfSnapshot.swift app/SourcesShared/TopShelfPlan.swift \
  app/SourcesTV/TopShelfRecommendationStore.swift \
  app/Tests/TopShelfPlanTests.swift -o "$build_dir/top-shelf-plan"
"$build_dir/top-shelf-plan"
swiftc -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/TopShelfSnapshot.swift app/SourcesShared/TopShelfPlan.swift \
  app/SourcesShared/TraktArtworkPolicy.swift app/SourcesTV/TopShelfWideArtFetcher.swift \
  app/Tests/TopShelfWideArtFetcherTests.swift -o "$build_dir/top-shelf-wide-art"
"$build_dir/top-shelf-wide-art"
bash scripts/test-top-shelf-wide-pass.sh
# The decoded picture caches: their budgets, and what stays on screen when they are emptied.
swiftc -D POSTER_NEGATIVE_CACHE_POLICY_TESTING -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/PosterImageLoader.swift app/SourcesShared/HeroArtworkQualityPolicy.swift \
  app/Tests/HeroArtworkQualityPolicyTests.swift -o "$build_dir/hero-artwork"
"$build_dir/hero-artwork"
bash scripts/test-tv-backdrop-continuity.sh
swiftc -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/TopShelfSnapshot.swift app/SourcesTV/TopShelfPreviewFetcher.swift \
  app/Tests/TopShelfPreviewFetcherTests.swift -o "$build_dir/top-shelf-preview"
"$build_dir/top-shelf-preview"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/BecauseYouWatchedOwnerBoundaryContractTests.swift -o "$build_dir/watch-owner"
"$build_dir/watch-owner" "$repo_root"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/BecauseYouWatchedAccountOwnerCallsiteContractTests.swift -o "$build_dir/watch-account"
"$build_dir/watch-account" "$repo_root"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/BecauseYouWatchedHistoryPolicy.swift \
  app/Tests/BecauseYouWatchedHistoryPolicyContractTests.swift -o "$build_dir/watch-history"
"$build_dir/watch-history" "$repo_root"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/BecauseYouWatchedHistoryPolicy.swift \
  app/Tests/BecauseYouWatchedHistoryReceiptContractTests.swift -o "$build_dir/watch-history-receipt"
"$build_dir/watch-history-receipt" "$repo_root"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/BecauseYouWatchedHistoryPolicy.swift \
  app/Tests/BecauseYouWatchedGuestProvenancePolicyTests.swift -o "$build_dir/watch-guest-provenance"
"$build_dir/watch-guest-provenance"
swiftc -parse-as-library -D DOCUMENT_HISTORY_STANDALONE_TEST -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/DetailMetaRecoveryPolicy.swift app/SourcesShared/LibraryWatchedMutationPolicy.swift \
  app/SourcesShared/BecauseYouWatchedDocumentHistory.swift \
  app/Tests/BecauseYouWatchedDocumentHistoryTests.swift -o "$build_dir/watch-document-history"
"$build_dir/watch-document-history"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/OwnerHistoryStore.swift app/Tests/OwnerHistoryStoreTests.swift \
  -o "$build_dir/owner-history"
"$build_dir/owner-history"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/OwnerHistoryInteropContractTests.swift -o "$build_dir/owner-history-interop"
"$build_dir/owner-history-interop" "$repo_root"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/BecauseYouWatchedCredentialBoundaryContractTests.swift -o "$build_dir/watch-credentials"
"$build_dir/watch-credentials" "$repo_root"
swiftc -strict-concurrency=complete -warnings-as-errors \
  app/Sources/Player/PlainCaptionText.swift \
  app/Sources/Player/AVNativeSubtitleOverlayBridge.swift \
  app/Tests/AVNativeSubtitleOverlayBridgeTests.swift -o "$build_dir/native-subtitle-bridge"
"$build_dir/native-subtitle-bridge"
swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -D VORTX_AETHER_ENGINE \
  app/Sources/Player/MPVTrack.swift app/Sources/Player/AudioLanguagePolicy.swift \
  app/SourcesShared/SourcePresentationPolicy.swift app/Sources/Player/CaptionMenu.swift \
  app/Sources/Player/CaptionOffers.swift app/Tests/CaptionMenuTests.swift -o "$build_dir/caption-menu"
"$build_dir/caption-menu"
swiftc -strict-concurrency=complete -warnings-as-errors \
  app/Sources/Player/AVEmbeddedSubtitleBackground.swift \
  app/Tests/AVEmbeddedSubtitleBackgroundTests.swift -o "$build_dir/native-subtitle-background"
"$build_dir/native-subtitle-background"
swiftc -strict-concurrency=complete -warnings-as-errors \
  app/Sources/Player/DVPlaybackPolicy.swift app/Sources/Player/VortXRemuxBuffer.swift \
  app/Sources/Player/VortXHostedResponse.swift \
  app/Sources/Player/PlayerStallPolicy.swift app/Sources/Player/VortXHLSSeekAnchorState.swift \
  app/Sources/Player/AudioLanguagePolicy.swift app/Sources/Player/MultiAudioPolicy.swift \
  app/Sources/Player/PlainCaptionText.swift \
  app/Sources/Player/SubtitleRenditionPolicy.swift app/Tests/PlayerLiveContractTests.swift \
  -o "$build_dir/player-live"
"$build_dir/player-live"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/DownloadResumeLaunchContractTests.swift -o "$build_dir/download-resume-launch"
"$build_dir/download-resume-launch"
bash scripts/test-film-watch-orders.sh
bash scripts/test-mpv-seek-settlement.sh
# Links that open VortX: the Apple parser, the iPhone, iPad and Mac admission and the twins' source checks.
bash scripts/test-vortx-link.sh
python3 scripts/tests/test_vortx_link_twins.py
