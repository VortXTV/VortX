#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(pwd)/app/build"
root="${RELEASE_AGENDA_TEST_ROOT:-$root}"
mkdir -p "$root"
dir="$(mktemp -d "$root/calendar.XXXXXXXX")"
trap 'rm -f "$dir/agenda" "$dir/reminders" "$dir/metadata.swift" "$dir/grid"; rmdir "$dir"' EXIT
swiftc -swift-version 6 -o "$dir/agenda" app/SourcesShared/ReleaseAgenda.swift app/Tests/ReleaseAgendaTests.swift
"$dir/agenda"
swiftc -swift-version 6 -warnings-as-errors -o "$dir/reminders" app/SourcesShared/ReleaseAgenda.swift \
    app/SourcesShared/EpisodeReminders.swift app/Tests/EpisodeReminderTests.swift
"$dir/reminders"
# Use the shipping decoders for release and identity checks, without a player or transport.
{
    echo 'import Foundation'
    echo 'struct CoreStream: Decodable, Equatable, Sendable { let ytId: String? }'
    sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreMetaItem:/,/^}/p; /^struct CoreMetaBehaviorHints:/,/^}/p; /^struct CoreLink:/,/^}/p;
            /^struct CoreVideo:/,/^}/p; /^extension Array where Element == CoreVideo {/,/^}/p;
            /^extension ISO8601DateFormatter {/,/^}/p' app/SourcesShared/CoreModels.swift
} > "$dir/metadata.swift"
swiftc -swift-version 6 -parse-as-library -warnings-as-errors -j 1 -o "$dir/grid" "$dir/metadata.swift" \
    app/SourcesShared/{AddonDisplayText,ReleaseAgenda,ReleaseGrid,EpisodeReminders,LiveGuide}.swift app/Tests/ReleaseGridTests.swift
"$dir/grid"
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
require('SourcesShared/SettingsBackup', '"vortx.episodeReminders."', '"stremiox.notifyNewEpisodes"')
for file in ['SourcesTV/SettingsView', 'SourcesiOS/iOSSettingsView']:
    require(file, 'EpisodeReminderSettings(')
for file in ['SourcesTV/DetailView', 'SourcesiOS/iOSDetailView']:
    require(file, 'SeriesReminderButton(')
for file in ['SourcesTV/VortXTVApp', 'SourcesiOS/VortXiOSApp']:
    require(file, 'EpisodeReminderLifecycle(')
require('SourcesShared/ReleaseCalendarModel', 'EpisodeReminderCenter.shared.replaceCalendar(', 'UpcomingEpisodeReminder(scope: scope)')
require('SourcesShared/EpisodeReminderCenter', 'ReleaseCalendarModel.scope(core, account, profiles)',
        '.onReceive(core.metaDetailsPublisher)', 'retireLiveSchedule(core.metaDetails?.meta)',
        'hasScheduledVideos == true', 'next.withdraw(series)',
        'sync.isSignedIn', 'binding.credential.scope', 'credentialScopeDidChangeNote', '.NSCalendarDayChanged',
        '.NSSystemTimeZoneDidChange', 'if $0 == .active', 'CINEMA_UI_SMOKE_RENDERER')
source = Path('app/SourcesShared/EpisodeReminderCenter.swift').read_text()
assert source.count('.requestAuthorization(') == 1
enable = source.split('func enable(')[1].split('private func refresh(')[0]
before, after = enable.split('.requestAuthorization(')
assert all('token == requestToken, owns(scope)' in side for side in [before, after])
assert 'removeAllPendingNotificationRequests(' not in source and 'URLSession' not in source
assert 'NewEpisodeNotifications.' not in Path('app/SourcesiOS/VortXiOSApp.swift').read_text()
require('SourcesShared/AmbientScreen', 'calendar.$upcoming')
require('SourcesiOS/iOSRootView', 'releaseCalendar.visibleEpisodes.map', 'releaseCalendar.visibleMovies.map')
require('SourcesTV/HomeView', 'ForEach(releaseCalendar.visibleMovies)')
require('SourcesTV/HomeView', 'UpcomingCalendarLink(', 'Text(m.releaseDateLabel)', 'UpcomingEpisodesRow(items: releaseCalendar.visibleEpisodes, calendar: releaseCalendar', 'releaseCalendar.isCurrent')
require('SourcesiOS/iOSRootView', 'UpcomingCalendarLink(', 'if !isUpcoming && shouldPresentQuickView(', 'if rail.upcomingCalendar == nil', 'onTap: handleTap, upcomingCalendar: releaseCalendar')
for file in ['SourcesTV/SettingsView','SourcesiOS/iOSSettingsView']:
    require(file, 'UpcomingView(model:')
print('Apple Home and Settings use the shared Upcoming screen')
PY
