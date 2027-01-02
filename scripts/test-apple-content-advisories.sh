#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="${ADVISORY_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$scratch"
dir=$(mktemp -d "$scratch/advisories.XXXXXX")
trap 'rm -rf "$dir"' EXIT
export TMPDIR="$(cd "$dir" && pwd)"
# Use the actual metadata decoders and provider selection with inert viewer and trailer inputs.
{
    echo 'import Foundation'
    echo 'struct CoreStream: Decodable, Equatable, Sendable { let ytId: String? }'
    sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreMetaItem:/,/^}/p; /^struct CoreMetaBehaviorHints:/,/^}/p;
        /^struct CoreLink:/,/^}/p; /^struct CoreVideo:/,/^}/p; /^extension Array where Element == CoreVideo {/,/^}/p;
        /^extension ISO8601DateFormatter {/,/^}/p' app/SourcesShared/CoreModels.swift
    sed -n '/^struct CoreResourceRequest:/,/^}/p; /^struct CoreResourcePath:/,/^}/p;
        /^enum CoreLoadable</,/^}/p; /^extension CoreLoadable: Sendable/p;
        /^struct CoreMetaSelection:/,/^}/p; /^struct CoreMetaEntry:/,/^}/p' app/SourcesShared/CoreModels.swift
    cat <<'SWIFT'
enum ProfileStore {
    static func activeDisabledAddons() -> Set<String> { ["disabled"] }
    static func activeAddonOrder(accountOrder: [String]) -> [String] { accountOrder }
}
enum ProfileAddonPreferencesPolicy { static func identity(_ value: String) -> String { value } }
enum VortXSyncManager { static let appliedAddonOrder = ["disabled", "preferred", "other"] }
struct CoreMetaDetails: Decodable {
    let selected: CoreMetaSelection?
    let metaItems: [CoreMetaEntry]
SWIFT
    sed -n '/^    private var preferredMetadata:/,/^    }/p;
        /^    var advisoryMetadata:/,/^    }/p' app/SourcesShared/CoreModels.swift
    echo '}'
} > "$dir/Models.swift"
swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors "$dir/Models.swift" \
    app/SourcesShared/ContentAdvisory.swift app/Tests/ContentAdvisoryTests.swift -o "$dir/test"
"$dir/test"
python3 - <<'PY'
from pathlib import Path
for path in ['Sources/PlayerScreen', 'SourcesTV/TVPlayerView']:
    text = Path('app/' + path + '.swift').read_text()
    start = text.split('private func publishAssetSanityStartEffectsIfNeeded(', 1)[1].split('\n    }', 1)[0]
    assert start.count('advisories.start(') == 1
    assert start.index('if firstFrameCover.acceptStart(') < start.index('advisories.start(')
    for key in ('privatePlayback == nil', '!isTrailer', 'playbackMutationTarget', 'curMeta'):
        assert key in start[:start.index('advisories.start(')+200]
    assert 'ContentAdvisoryBanner(' in text and 'advisories.dismiss(' in text
for path in ['SourcesiOS/iOSDetailView', 'SourcesTV/DetailView']:
    assert Path('app/' + path + '.swift').read_text().count('ContentAdvisoryButton(') >= 2
tv = Path('app/SourcesTV/TVPlayerView.swift').read_text()
assert 'if type == .menu, let notice = activeAdvisory, skipPillSegment == nil' in tv
assert 'if identity == "advisories.dismiss"' in tv
assert 'vortx.local.contentAdvisories.v1.' in Path('app/SourcesShared/DevicePlaybackMemory.swift').read_text()
source = Path('app/SourcesShared/ContentAdvisoryViews.swift').read_text()
bridge = Path('app/SourcesShared/CoreBridge.swift').read_text().split('private func refreshNativeProfiles(', 1)[1].split('\n    }', 1)[0]
assert bridge.index('nativePublishedAccountGeneration = snapshot.generation') < bridge.index('ContentAdvisoryMemory.reconcile(')
profiles = Path('app/SourcesShared/Profiles.swift').read_text().split('func removeDeletedSourceBadgeChoices()', 1)[1].split('\n    }', 1)[0]
assert 'ContentAdvisoryMemory.removeDeleted(deleted)' in profiles
assert 'target.stillOwnsCurrentContext(' in source and 'DevicePlaybackMemory.ownerKey' in source
assert 'isUnrestrictedActiveAdult(' in source and 'pinChallenge == nil' in source
assert all(term not in source for term in ['URLSession', 'URLRequest', 'DiagnosticsLog', 'openURL'])
print("PASS Apple title, episode, accepted-start, private, viewer, purge and dismissal wiring")
PY
