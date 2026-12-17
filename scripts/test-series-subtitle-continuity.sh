#!/usr/bin/env bash
# Per-series subtitle memory and the load-time subtitle decision. Whole production files with RAM-only
# profile/preference collaborators; no app build, network, player or saved-data operation.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
subtitle_test_dir=$(mktemp -d app/build/series-subtitle-continuity.XXXXXX)
trap 'rm -rf "$subtitle_test_dir"' EXIT
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization -parse-as-library \
  -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -module-cache-path "$subtitle_test_dir/module-cache" \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/Sources/Player/MPVTrack.swift \
  app/Sources/Player/TrackSelector.swift \
  app/Sources/Player/AutomaticCaptionChoice.swift \
  app/Sources/Player/SeriesSubtitleContinuity.swift \
  app/SourcesShared/SeriesSubtitleMemory.swift \
  app/SourcesShared/SeriesSourceSticky.swift \
  app/Tests/SeriesStickyFixtureSupport.swift \
  app/Tests/SeriesSubtitleContinuityTests.swift -o "$subtitle_test_dir/continuity"
"$subtitle_test_dir/continuity"
