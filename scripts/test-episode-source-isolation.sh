#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
episode_test_dir=$(mktemp -d app/build/episode-source-isolation.XXXXXX)
# Compile the production exact-origin check against the collector fixture's stream model.
{
  echo 'import Foundation'
  sed -n '/^struct SourceOrigin: Equatable, Sendable {$/,/^}$/p' app/SourcesShared/CoreModels.swift
} > "$episode_test_dir/SourceOrigin.swift"
xcrun swiftc --version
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
