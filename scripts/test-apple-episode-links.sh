#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${EPISODE_LINKS_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
dir=$(mktemp -d "$root/episode-links.XXXXXX")
trap 'rm -rf "$dir"' EXIT
export TMPDIR="$dir"
{
    echo 'import Foundation'
    echo 'struct CoreStream: Decodable, Equatable, Sendable { let ytId: String? }'
    sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreMetaItem:/,/^}/p; /^struct CoreMetaBehaviorHints:/,/^}/p;
        /^struct CoreLink:/,/^}/p; /^struct CoreVideo:/,/^}/p; /^extension Array where Element == CoreVideo {/,/^}/p;
        /^extension ISO8601DateFormatter {/,/^}/p; /^struct CoreResourceRequest:/,/^}/p;
        /^struct CoreResourcePath:/,/^}/p; /^enum CoreLoadable</,/^}/p; /^extension CoreLoadable: Sendable/p;
        /^struct CoreMetaSelection:/,/^}/p; /^struct CoreMetaEntry:/,/^}/p' app/SourcesShared/CoreModels.swift
    cat <<'SWIFT'
enum ProfileStore {
    static func activeDisabledAddons() -> Set<String> { ["disabled"] }
    static func activeAddonOrder(accountOrder: [String]) -> [String] { accountOrder }
}
enum VortXSyncManager { static let appliedAddonOrder = ["disabled", "preferred", "other"] }
struct CoreMetaDetails: Decodable, Sendable {
    let selected: CoreMetaSelection?
    let metaItems: [CoreMetaEntry]
SWIFT
    sed -n '/^    private var preferredMetadata:/,/^    }/p; /^    var selectedEpisodeProvider:/p;
        /^    var advisoryMetadata:/,/^    }/p; /^    var meta: CoreMetaItem?/p' app/SourcesShared/CoreModels.swift
    echo '}'
    # Retain the exact episode identity rules used by the detail focus destination.
    echo 'enum EpisodeChart {'
    sed -n '/^    struct Target:/,/^    }/p; /^    .*struct Coordinate:/,/^    }/p' app/SourcesShared/EpisodeChart.swift
    echo '}'
    echo 'struct TVLinkSpoilers { var spoilerSafe = true; var focusedEpisode: String?; var numberedFocus: String?'
    sed -n '/^    private func spoilerVeiled(_ v: CoreVideo/,/^    }/p' app/SourcesTV/DetailView.swift | sed 's/private func/func/'
    echo '}'
} > "$dir/Models.swift"
swiftc -j 1 -parse-as-library -swift-version 6 -warnings-as-errors -module-cache-path "$root/cache" \
    "$dir/Models.swift" app/SourcesShared/{ReleaseAgenda,ProfileAddonPreferences,EpisodeLinks}.swift \
    app/Tests/EpisodeLinksTests.swift -o "$dir/test"
"$dir/test"
python3 - <<'PY'
from pathlib import Path
for host in ['SourcesTV/DetailView', 'SourcesiOS/iOSDetailView']:
    view = Path('app/' + host + '.swift').read_text()
    assert 'EpisodeLinksControl(' in view and 'episodeNumberingPrivate' in view, host
    assert 'episodeNumberLabels?.title(' in view, host
    assert 'jump: jumpToChartEpisode' in view and '.source.isPrivate' in view
controls = Path('app/SourcesShared/EpisodeLinksControl.swift').read_text()
for required in ['isUnrestrictedActiveAdult(', 'preferenceProfile(', '.isNavigationCurrent(',
                 '.currentMetaLoadTarget', '.onExitCommand', '.keyboardShortcut(.cancelAction)',
                 '.suppressHousekeeping', 'EpisodeChartJump(', '.isCurrent(', '.accessibilityLabel']:
    assert required in controls, required
for forbidden in ['URLSession', 'loadMeta(', 'loadStreams(', 'markWatched', 'markSeasonWatched',
                  'playEpisode(', 'TraktSync', 'thumbnail', 'overview', 'episodeTitle']:
    assert forbidden not in controls, forbidden
for file in ['DevicePlaybackMemory', 'SettingsBackup', 'RecommendationFeedback']:
    assert 'vortx.local.episodeLinks.v1.' in Path('app/SourcesShared/' + file + '.swift').read_text()
assert 'additionalValidation?()' in Path('app/SourcesShared/EpisodeChartControl.swift').read_text()
tv = Path('app/SourcesTV/DetailView.swift').read_text()
assert 'request.validation?() != false' in tv and 'validation: jump.additionalValidation' in tv
assert 'let revealed = isWatched || (spoilerSafe && !spoilerVeiled(v, isWatched: isWatched))' in tv
print('PASS phone, tablet, Mac and TV focus-only routes, viewer, private route and storage gates')
PY
