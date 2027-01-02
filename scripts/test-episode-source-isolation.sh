#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
episode_test_dir=$(mktemp -d app/build/episode-source-isolation.XXXXXX)
# Exercise the production group merge, stream hints and exact-origin check against the fixture's streams.
{
  echo 'import Foundation'
  sed -n '/^enum DebridService: /,/^    var id: /p' app/SourcesShared/DebridKeys.swift
  echo '}'
  sed -n '/^struct CoreStreamBehaviorHints:/,/^}$/p
          /^struct CoreProxyHeaders:/,/^}$/p
          /^struct CoreStreamSourceGroup:/,/^}$/p
          /^struct SourceOrigin: Equatable, Sendable {$/,/^}$/p' app/SourcesShared/CoreModels.swift
} > "$episode_test_dir/SourceOrigin.swift"
xcrun swiftc --version
sed -n '/^struct MetaPreview:/,/^}$/p' app/SourcesShared/Addon.swift > "$episode_test_dir/MetaPreview.swift"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  "$episode_test_dir/MetaPreview.swift" app/SourcesShared/ArtworkFallbackPolicy.swift \
  app/SourcesShared/EpisodeNavigator.swift app/SourcesShared/PlayerBrowsePolicy.swift app/Tests/PlayerBrowsePolicyTests.swift \
  -o "$episode_test_dir/player-browser"
"$episode_test_dir/player-browser"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  "$episode_test_dir/MetaPreview.swift" app/SourcesShared/ArtworkFallbackPolicy.swift \
  app/SourcesShared/EpisodeNavigator.swift app/SourcesShared/PlayerBrowsePolicy.swift \
  app/Tests/EpisodeNavigatorTests.swift -o "$episode_test_dir/episode-navigator"
"$episode_test_dir/episode-navigator"
{
  echo 'import Foundation'
  echo 'enum CoreMetaItem { enum Credit {'
  sed -n '/^        static func text(_ raw: String?)/,/^        }$/p' app/SourcesShared/CoreModels.swift
  echo '} }'
  sed -n '/^struct CoreLink:/,/^}$/p; /^struct CoreVideo:/,/^}$/p; /^extension ISO8601DateFormatter {/,/^}$/p' app/SourcesShared/CoreModels.swift
  sed -n '/^struct EpisodeScores:/,/^}$/p' app/SourcesShared/VortXRatings.swift | sed '/^    var ratings: MDBListRatings {/,/^    }/d'
} > "$episode_test_dir/EpisodeDetailModels.swift"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  "$episode_test_dir/EpisodeDetailModels.swift" app/SourcesShared/EpisodeNavigator.swift \
  app/SourcesShared/EpisodeDetailPage.swift app/Tests/EpisodeDetailPageTests.swift -o "$episode_test_dir/episode-page"
"$episode_test_dir/episode-page"
# Read-only saved movie list. Compile the genuine register and authority models against the
# existing synthetic CoreBridge up to the read/seed boundary, with no write or export APIs.
{
  echo 'import Foundation'
  sed -n '/^indirect enum VortxJSON:/,/^}$/p' app/SourcesShared/VortxResourceBridge.swift
  sed -n '/^enum VortxNativeError:/,/^}$/p' app/SourcesShared/VortxNativeRuntime.swift
  sed -n '/^struct NativePlaylistReceiptOwner:/,/^}$/p' app/SourcesShared/NativePlaylistCloudReceiptLedger.swift
  echo 'enum VortxNativeHostPreferences {'
  sed -n '/^    static let maxClock:/p; /^    static func validActor(/p' app/SourcesShared/VortxNativeHostPreferences.swift
  echo '}'
  sed '/^    func prepareNativePlaylistExportBudget(/,$d' app/Tests/SavedPlaylistStoreHostCollaborators.swift
  echo '    var nativePlaylistChangeRevision: UInt64 = 0'
  echo '}'
} > "$episode_test_dir/PlayerSavedOrderHost.swift"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  "$episode_test_dir/MetaPreview.swift" "$episode_test_dir/PlayerSavedOrderHost.swift" \
  app/SourcesShared/ArtworkFallbackPolicy.swift app/SourcesShared/EpisodeNavigator.swift app/SourcesShared/PlayerBrowsePolicy.swift \
  app/SourcesShared/PlaybackTitleQueuePolicy.swift \
  app/SourcesShared/VortxNativeHostFieldMutation.swift app/SourcesShared/VortxNativePlaylist.swift \
  app/SourcesShared/PlayerSavedOrder.swift app/Tests/PlayerSavedOrderTests.swift \
  -o "$episode_test_dir/player-saved-order"
"$episode_test_dir/player-saved-order"
xcodebuild -version
sw_vers -productVersion
uname -m
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/SourceSettlementPolicy.swift app/SourcesShared/NextEpisodePreparationWork.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/SourcesShared/SourceIndexContract.swift app/SourcesShared/SourceIndexIdentity.swift \
  app/SourcesShared/EpisodeEngineBindingRequest.swift app/SourcesShared/EpisodeSourceCollection.swift \
  app/SourcesShared/VXProbeRedaction.swift app/SourcesTV/TVSourcePanelPolicy.swift \
  "$episode_test_dir/SourceOrigin.swift" app/Tests/EpisodeSourceCollectionTests.swift \
  -o "$episode_test_dir/collection"
"$episode_test_dir/collection"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/SourceSettlementPolicy.swift app/Tests/SourceSettlementPolicyTests.swift \
  -o "$episode_test_dir/settlement"
"$episode_test_dir/settlement"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/NextEpisodePreparationWork.swift app/SourcesTV/NextEpisodePreloadPolicy.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/Tests/NextEpisodePreloadPolicyTests.swift -o "$episode_test_dir/preload"
"$episode_test_dir/preload"
xcrun swiftc -frontend -parse app/SourcesTV/TVPlayerView.swift app/SourcesTV/TVEpisodePanel.swift app/SourcesiOS/iOSDetailView.swift app/SourcesiOS/iOSNextEpisodePreparer.swift app/SourcesiOS/iOSRootView.swift app/Sources/PlayerScreen.swift
# Compile the actual early Watch admission and pending-rank handling with isolated page state.
sed 's/static let shared = InstalledDebridAccess()/static let shared = InstalledDebridAccess(read: { FixtureSettings.slots[$0] }, write: { FixtureSettings.slots[$0] = $1 })/' \
  app/SourcesShared/InstalledDebridAccess.swift > "$episode_test_dir/Access.swift"
grep -q 'FixtureSettings.slots' "$episode_test_dir/Access.swift"
{
  sed -n '/^enum DebridService: /,/^    var id: /p' app/SourcesShared/DebridKeys.swift
  echo '}'
  sed '/^    \/\/ PRODUCTION_WATCH/,$d' app/Tests/EarlyWatchRankTests.swift
  sed -n '/^    fileprivate struct Signature: Equatable {$/,/^    }$/p' app/SourcesShared/SourceListModel.swift
  sed -n '/^    struct PlaybackReceipt: Equatable {$/,/^    }$/p
          /^    func playbackReceipt(pin:/,/^    }$/p
          /^    struct EarlyWatch {$/,/^    var earlyWatchOffer: EarlyWatch? {$/p' app/SourcesShared/SourceListModel.swift
  sed -n '/^    var earlyWatchOffer: EarlyWatch? {$/,/^    }$/p' app/SourcesShared/SourceListModel.swift | sed '1d'
  sed -n '/^    func watchCanSkipRenewal(/,/^    }$/p
          /^    func awaitEarlyWatchRank(/,/^    }$/p
          /^    func admittedEarlyWatchOrigin(/,/^    }$/p' app/SourcesShared/SourceListModel.swift
  sed '1,/^    \/\/ PRODUCTION_WATCH/d; /^        \/\/ PRODUCTION_TV_PRESS/,$d' app/Tests/EarlyWatchRankTests.swift
  sed -n '/^    private func playBest($/,/^        let task = Task {/p' app/SourcesTV/DetailView.swift |
    sed -n '/^        if explicitSourceChoice.*didAutoPick = true/p'
  sed '1,/^        \/\/ PRODUCTION_TV_PRESS/d; /^        \/\/ PRODUCTION_TV_OBSERVER/,$d' app/Tests/EarlyWatchRankTests.swift
  awk '
    /^            for await _ in sourceList.selectionUpdates.observe\(\) \{$/ { start = $0 }
    /^                guard !Task.isCancelled, presenter.request == nil, !didAutoPick,/ { print start; active = 1 }
    active { print }
    active && /^            }$/ { exit }
  ' app/SourcesTV/DetailView.swift
  sed '1,/^        \/\/ PRODUCTION_TV_OBSERVER/d' app/Tests/EarlyWatchRankTests.swift
} > "$episode_test_dir/EarlyWatch.swift"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/SourceSettlementPolicy.swift "$episode_test_dir/Access.swift" "$episode_test_dir/EarlyWatch.swift" \
  -o "$episode_test_dir/early-watch"
"$episode_test_dir/early-watch"
