#!/usr/bin/env bash
# Subtitle timing purge gate (design 5.9): the saved hand timings `vortx.subtitleTiming.v3.<profile id>` are
# device playback memory and go with the rest of that class at sign-out, account adoption and profile
# deletion. Runs the real DevicePlaybackMemory purge against the real timing store on a private defaults file
# inside this runner's temporary build folder. No app build, network, player or engine; the app's own saved
# data and the preferences folder are never touched.
#
# Merge gate: this fails unless DevicePlaybackMemory.profileKeyPrefixes lists SubtitleTimingContract.MEMORY_KEY_PREFIX.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

mkdir -p app/build
purge_dir=$(mktemp -d app/build/subtitle-timing-purge.XXXXXX)
trap 'rm -rf "$purge_dir"' EXIT

# Only the engine reply value types are taken from the query file, as the core runner takes them.
query=app/SourcesShared/SubtitleReferenceNativeQuery.swift
marker='    private struct External:'
[[ "$(grep -cF -- "$marker" "$query")" == 1 ]] || fail "value type boundary changed in $query"
awk -v marker="$marker" 'index($0, marker) == 1 { exit } { print }' "$query" > "$purge_dir/native-query-values.swift"
printf '}\n' >> "$purge_dir/native-query-values.swift"

nice -n 15 xcrun swiftc -j 1 -num-threads 1 -parse-as-library \
  -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -module-cache-path "$purge_dir/module-cache" \
  "$purge_dir/native-query-values.swift" \
  app/SourcesShared/SubtitleTimingContract.swift \
  app/SourcesShared/SubtitleTimingMath.swift \
  app/SourcesShared/SubtitleTimingState.swift \
  app/Sources/Player/SubtitleTimingScope.swift \
  app/Sources/Player/SubtitleOffsetMemory.swift \
  app/SourcesShared/SubtitleTimingMemory.swift \
  app/SourcesShared/NextEpisodePreparationWork.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/SourcesShared/PreparedEpisodePickStore.swift \
  app/SourcesShared/ReceiverURLPolicy.swift \
  app/SourcesShared/LastStreamStore.swift \
  app/SourcesShared/SavedLinkVault.swift \
  app/SourcesShared/InfuseReturn.swift \
  app/SourcesShared/RecentPlayback.swift \
  app/SourcesShared/DevicePlaybackMemory.swift \
  app/SourcesShared/UsenetReleaseMemory.swift \
  app/SourcesShared/VerifiedTrackFacts.swift \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/SourcesShared/SeriesSubtitleMemory.swift \
  app/SourcesShared/SourceQuickFilterMemoryKeys.swift \
  app/SourcesShared/LiveGuide.swift \
  app/SourcesShared/LiveTVPreferences.swift \
  app/Tests/SubtitleTimingPurgeTests.swift -o "$purge_dir/purge"
SUBTITLE_TIMING_PURGE_DEFAULTS="$PWD/$purge_dir/purge-defaults" "$purge_dir/purge"
echo "subtitle timing purge: PASS"
