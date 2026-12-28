#!/bin/bash
# Compile just the production history index, visit and local ownership checks.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/watch-history.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
{
    echo 'import Foundation'
    sed -n '/^indirect enum VortxJSON:/,/^}/p' SourcesShared/VortxResourceBridge.swift
    echo 'enum EpisodeWatchPrefix {'
    sed -n '/struct HistoryKeys {/,/^    }$/p' SourcesShared/EpisodeWatchPrefix.swift
    echo '}'
} > "$work/HistoryTypes.swift"
sources=("$work/HistoryTypes.swift" SourcesShared/{PortableWatchHistory,WatchStatsAggregation,WatchHistoryCalendar}.swift)
swiftc -swift-version 6 -O "${sources[@]}" Tests/WatchHistoryCalendarTests.swift -o "$work/calendar"
"$work/calendar"
swiftc -swift-version 6 "${sources[@]}" SourcesShared/{LegacyWatchOwnership,WatchStatsModel}.swift \
    Tests/WatchStatsOwnerSourceUnit/{Collaborators,ModelFixtureSuffix,Entry}.swift -o "$work/owner"
"$work/owner"
