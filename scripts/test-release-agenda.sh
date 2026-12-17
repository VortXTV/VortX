#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir="$(mktemp -d app/build/calendar.XXXXXXXX)"
trap 'rm -f "$dir/agenda"; rmdir "$dir"' EXIT
swiftc -swift-version 6 -o "$dir/agenda" app/SourcesShared/ReleaseAgenda.swift app/Tests/ReleaseAgendaTests.swift
"$dir/agenda"
python3 - <<'PY'
from pathlib import Path
def require(file, *fragments):
    text = Path('app/' + file + '.swift').read_text()
    for part in fragments:
        assert part in text, file + ' must use ' + part
require('SourcesShared/ReleaseCalendarModel', 'ReleaseAgenda.month(', 'ReleaseAgenda.export(', '.fileExporter(', 'selected.contains(', 'model.isCurrent', 'guard !Task.isCancelled', 'capability.isCurrent()', '!ProfileStore.activeIsKids()', 'owner == scope', 'document?.revoke()', 'UpcomingView(model: model, opensMonth: true)')
require('SourcesShared/ReleaseCalendarModel', 'selected.isSubset(of: Set(events))', 'ReleaseAgenda.Stamp.parse(video.released)',
        'ReleaseAgenda.isSaved(removed: item.removed, temp: item.temp, previouslyWatched: item.previouslyWatched)',
        'ReleaseAgenda.merged(built.rows, cached: self.upcoming,', 'ReleaseAgenda.merged(built.rows, cached: self.upcomingMovies,')
require('SourcesShared/ReleaseCalendarModel', 'libraryFilter.visible(upcoming, type: "series"',
        'libraryFilter.visible(upcomingMovies, type: "movie"', 'publisher(for: Self.filterChanged)',
        'model.visibleEpisodes.map(', 'model.visibleMovies.map(', 'ReleaseAgenda.libraryKey(', 'model.setLibraryOnly(value, for: owner)', 'owner == model.owner')
require('SourcesShared/AmbientScreen', 'calendar.$upcoming')
require('SourcesiOS/iOSRootView', 'releaseCalendar.visibleEpisodes.map', 'releaseCalendar.visibleMovies.map')
require('SourcesTV/HomeView', 'ForEach(releaseCalendar.visibleMovies)')
require('SourcesTV/HomeView', 'UpcomingCalendarLink(', 'Text(m.releaseDateLabel)', 'UpcomingEpisodesRow(items: releaseCalendar.visibleEpisodes, calendar: releaseCalendar', 'releaseCalendar.isCurrent')
require('SourcesiOS/iOSRootView', 'UpcomingCalendarLink(', 'if !isUpcoming && shouldPresentQuickView(', 'if rail.upcomingCalendar == nil', 'onTap: handleTap, upcomingCalendar: releaseCalendar')
for file in ['SourcesTV/SettingsView','SourcesiOS/iOSSettingsView']:
    require(file, 'UpcomingView(model:')
print('Apple Home and Settings use the shared Upcoming screen')
PY
