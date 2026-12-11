#!/usr/bin/env bash
# Retained next-episode preparation on iOS and macOS: identity fences, the bounded attempt policy (gate,
# in-flight guard, transport re-warm, thirty-minute freshness), the refresh source identity guard, the
# same-source rewarm wiring, and the per-series prepared pick that Continue Watching "Up next" can start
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
  app/SourcesShared/NextEpisodePreparationWork.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/SourcesShared/PreparedEpisodePickStore.swift \
  app/Tests/PreparedEpisodePickStoreTests.swift \
  -o "$test_dir/pick"
"$test_dir/pick"
