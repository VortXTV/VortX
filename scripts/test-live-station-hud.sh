#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p "${TMPDIR:-app/build}"
dir=$(mktemp -d "${TMPDIR:-app/build}/live-station-hud.XXXXXX")
trap 'rm -rf "$dir"' EXIT
xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  app/SourcesShared/LiveGuide.swift app/SourcesShared/LiveTVPreferences.swift \
  app/Sources/Player/{MPVTrack,AudioLanguagePolicy}.swift \
  app/SourcesShared/LiveStationHUDPolicy.swift app/Tests/LiveStationHUDTests.swift -o "$dir/stations"
"$dir/stations"

xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  app/SourcesShared/LiveGuide.swift app/SourcesShared/LiveTVPreferences.swift \
  app/Sources/Player/{MPVTrack,AudioLanguagePolicy,PlayerAudioDelayControl,PlayerLiveStation}.swift \
  app/SourcesShared/LiveStationHUDPolicy.swift app/Tests/LiveStationPlayerTests.swift -o "$dir/player"
"$dir/player"

xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
  app/SourcesShared/RecommendationFeedback.swift app/Tests/RecommendationFeedbackTests.swift -o "$dir/owners"
"$dir/owners"

# The player shells depend on native frameworks. Exercise their UI hookup without starting an engine.
for player in app/Sources/PlayerScreen.swift app/SourcesTV/TVPlayerView.swift; do
  grep -Fq 'protectAudio: stationProtectsAudio ||' "$player"
  grep -Fq 'applyAutomaticSelections, !stationProtectsAudio,' "$player"
  for marker in 'LiveStationHUD(' 'openStationHUD(' 'restoreStation(' 'rememberStation(.language(' \
                'rememberStation(.delay(' 'rememberStation(.size(' 'stationSession?.isCurrent' 'station.open(' ; do
    grep -Fq "$marker" "$player" || { echo "Missing $marker in $player" >&2; exit 1; }
  done
done
for detail in app/SourcesiOS/iOSDetailView.swift app/SourcesTV/DetailView.swift; do
  grep -Fq 'stationOrigin:' "$detail"
done
for surface in app/SourcesiOS/iOSLiveView.swift app/SourcesTV/LiveView.swift app/SourcesShared/LiveGuideGrid.swift; do
  grep -Fq 'LiveStationHistory()' "$surface"
  grep -Fq 'history.permits(' "$surface" || grep -Fq 'history.action(' "$surface"
done
grep -Fq 'stationViewer == LiveStationHistory.currentViewer' app/SourcesShared/LiveGuideGrid.swift
grep -Fq '.stationPlayback.' app/SourcesShared/RecommendationFeedback.swift
grep -Fq 'LiveStationHUD.swift' scripts/test-live-guide-views.sh
grep -Fq 'ScrollView(.horizontal' app/SourcesShared/LiveStationHUD.swift
if grep -E 'URLSession|AsyncImage|loadMeta\(|loadStreams\(|\.request\(|\.fetch\(' app/SourcesShared/LiveStationHUD*.swift; then exit 1; fi
echo 'Station controls wired on each host with local-only guide data'
