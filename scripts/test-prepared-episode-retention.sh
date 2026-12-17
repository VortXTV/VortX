#!/usr/bin/env bash
# Retained next-episode preparation on iOS and macOS: identity fences, the bounded attempt policy (gate,
# in-flight guard, transport re-warm, thirty-minute freshness), the refresh source identity guard, the
# same-source rewarm wiring, the raw torrent warm gate and near-credits keep warm, the bounded range warm
# (head and tail reads), and the per-series prepared pick that Continue Watching "Up next" can start
# directly.
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p app/build
test_dir=$(mktemp -d app/build/prepared-episode-retention.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT

xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/NextEpisodePreparationWork.swift \
  app/SourcesTV/NextEpisodePreloadPolicy.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/Tests/PreparedEpisodeRetentionPolicyTests.swift \
  -o "$test_dir/retention"
"$test_dir/retention"

xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/PreparedEpisodeRefreshWiringTests.swift \
  -o "$test_dir/refresh-wiring"
"$test_dir/refresh-wiring"

xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/BoundedRangeWarmup.swift \
  app/Tests/BoundedRangeWarmupTests.swift \
  -o "$test_dir/range-warmup"
"$test_dir/range-warmup"

xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/NextEpisodePreparationWork.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/SourcesShared/PreparedEpisodePickStore.swift \
  app/Tests/PreparedEpisodePickStoreTests.swift \
  -o "$test_dir/pick"
"$test_dir/pick"

# Compile the production admission check with the RAM-only profile and sticky-store fixtures.
{
  cat app/Tests/AppleCWPendingStartTests.swift
  sed -n '/^@MainActor private struct iOSContinueWatchingStart {/,/^}$/p' app/SourcesiOS/iOSRootView.swift
} > "$test_dir/PendingStart.swift"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/SourcesShared/SeriesSourceSticky.swift \
  app/Tests/SeriesStickyFixtureSupport.swift \
  app/SourcesShared/NextEpisodePreparationWork.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/SourcesShared/PreparedEpisodePickStore.swift \
  "$test_dir/PendingStart.swift" -o "$test_dir/pending-start"
"$test_dir/pending-start"

# Compile the prepared player and overlay reads with distinct in-memory positions.
{
  cat app/Tests/PreparedEpisodeResumeTests.swift
  echo 'private extension Player {'
  sed -n '/^    private func localPreparedResumeOffset(/,/^    }$/p' app/SourcesTV/TVPlayerView.swift
  echo '}'
  echo 'private extension ProfileStore {'
  sed -n '/^    func resumeOffset(for meta: PlaybackMeta)/,/^    }$/p' app/SourcesShared/Profiles.swift
  echo '}'
  echo 'private enum EpisodePlaybackIdentity {'
  sed -n '/^    static func savedResumeTargetsDifferentEpisode(/,/^    }$/p' app/SourcesShared/CoreModels.swift
  echo '}'
} > "$test_dir/PreparedResume.swift"
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
  "$test_dir/PreparedResume.swift" -o "$test_dir/prepared-resume"
"$test_dir/prepared-resume"
