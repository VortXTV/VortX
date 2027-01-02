#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="${CINEMA_INTRO_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$scratch"
dir=$(mktemp -d "$scratch/cinema-intro.XXXXXX")
trap 'rm -rf "$dir"' EXIT
export TMPDIR="$dir"

# Real metadata, guide, trailer admission and export rules. No app defaults, credentials or player.
{
    echo 'import Foundation'
    sed -n '/^enum VideoDelivery /,/^}/p' app/SourcesShared/NextVideoBuffer.swift
    echo 'enum Keychain { static let fallbackKeyPrefix = "fixture."; static let invalidationKeyPrefix = "inert." }'
    echo 'enum StremioServer { static let trailerResolverBase = "https://fixture.invalid" }'
    cat <<'SWIFT'
struct CoreStream: Decodable, Equatable, Sendable {
    struct Hints: Decodable, Equatable, Sendable { let proxyHeaders: [String: String]? }
    let ytId, url, infoHash, nzbUrl, externalUrl, vortxProvider: String?
    let nzbUrls: [String]?
    let behaviorHints: Hints?
    let mediaServerPlaybackURL: URL?
    let mediaServerSelectionID: UUID?
    var isYouTubeTrailer: Bool { ytId != nil }
}
SWIFT
    sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreMetaItem:/,/^}/p; /^struct CoreMetaBehaviorHints:/,/^}/p;
        /^struct CoreLink:/,/^}/p; /^struct CoreVideo:/,/^}/p; /^extension Array where Element == CoreVideo {/,/^}/p;
        /^extension ISO8601DateFormatter {/,/^}/p' app/SourcesShared/CoreModels.swift
    sed -n '/^enum SettingsBackup {/,/^    static func isSyncable(/p;
        /^    static func isSyncable(/,/^    }/{ /^    static func isSyncable(/!p; }' app/SourcesShared/SettingsBackup.swift
    echo '}'
} > "$dir/Models.swift"
echo 'import Foundation' > "$dir/Session.swift"
sed -n '/^@MainActor private struct CinemaIntroViewer:/,/^}/p;
        /^@MainActor struct CinemaIntroSession:/,/^}/p' app/SourcesShared/CinemaIntroViews.swift |
    sed 's/UserDefaults.standard/IntroDefaults.standard/g' >> "$dir/Session.swift"

swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors "$dir/Models.swift" \
    app/SourcesShared/{ContentAdvisory,TrailerRequest,CinemaIntro}.swift \
    "$dir/Session.swift" app/Tests/{CinemaIntroSessionFixture,CinemaIntroTests}.swift -o "$dir/checks"
"$dir/checks"

python3 - <<'PY'
from pathlib import Path
apple = Path('app/SourcesShared')
read = lambda name: (apple / (name + '.swift')).read_text()
for name in ('DevicePlaybackMemory', 'RecommendationFeedback', 'SettingsBackup'):
    assert '"vortx.local.cinemaIntro.v1."' in read(name), name
controls = read('CinemaIntroViews')
for token in ('AdvisoryViewer.current', 'suppressHousekeeping', 'advisoryMetadata', 'selectedEpisodeProvider',
              'playbackReceiptIsCurrent(', 'admittedEarlyWatchOrigin(', 'WatchPartyLobby.shared',
              'onExitCommand', 'onPlayPauseCommand', '.cancelAction', '.defaultAction',
              'accessibilityVoiceOverEnabled', 'scenePhase', 'engineObservationActive',
              'AddonURLGuard.validate(direct, access: .publicNetwork)', '.muted(true', 'trailerAutoplayCovered('):
    assert token in controls, token
assert 'isUnrestrictedActiveAdult(' in read('ContentAdvisoryViews')
assert 'UserDefaults.didChangeNotification' in controls and 'choicesAreCurrent' in controls
assert all(term not in controls for term in ('URLSession', 'DiagnosticsLog', 'openURL', 'DebridCoordinator', 'loadMeta('))
for base, name, settings in [('SourcesiOS','iOSDetailView','iOSSettingsView'), ('SourcesTV','DetailView','SettingsView')]:
    folder = Path('app') / base
    detail = (folder / (name + '.swift')).read_text()
    assert detail.count('CinemaIntroSession(') == 1
    assert detail.count('.cinemaIntroCover(') == 1
    assert 'CinemaIntroSettings()' in (folder / (settings + '.swift')).read_text()
    assert 'initialResumeFromLink' in detail and 'playbackQueueToken' in detail
    assert 'launchEnginePreference == nil' in detail
print('PASS Apple local storage, playback routes, stale selection and accessible input wiring')
PY
