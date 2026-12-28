#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/title-actions.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export TMPDIR="$PWD/$dir"
# Feed the real JSON decoders into the title actions with the offline resource test host.
python3 - "$dir/Models.swift" <<'PY'
import sys
from pathlib import Path
source = Path('app/SourcesShared/CoreModels.swift').read_text()
with Path(sys.argv[1]).open('w') as out:
    print('import Foundation', file=out)
    for marker in ['struct CoreMetaItem:', 'struct CoreMetaBehaviorHints:', 'struct CoreLink:',
                   'struct PlayerLoadToken:', 'struct PlayerLoadProvenanceState:', 'struct CoreVideo:', 'extension Array where Element == CoreVideo {',
                   'extension ISO8601DateFormatter {', 'enum EpisodePlaybackIdentity {', 'struct CoreStream:',
                   'struct CoreStreamBehaviorHints:', 'struct CoreProxyHeaders:', 'extension CoreStream {']:
        assert source.count(marker) == 1, marker
        start = source.index(marker)
        print(source[start:source.index('\n}', start)+2], file=out)
    source = Path('app/SourcesShared/AppleCWSeasonRolloverPolicy.swift').read_text()
    for marker in ['struct AppleCWSeriesEpisode:', 'struct AppleCWSeriesInventory:', 'enum AppleCWSeriesRefreshResult:',
                   'enum AppleCWSeriesTerminalDecision:', 'enum AppleCWSeriesTerminalPolicy {']:
        assert source.count(marker) == 1, marker
        start = source.index(marker)
        print(source[start:source.index('\n}', start)+2], file=out)
PY
swiftc -j 2 -parse-as-library -swift-version 6 -warnings-as-errors "$dir/Models.swift" \
    app/SourcesShared/{TrailerRequest,UsenetStreamValidation,VortXLink}.swift \
    app/Tests/{ProviderResourceHostStubs,AppleTitleActionTests}.swift -o "$dir/fixture"
"$dir/fixture"
python3 - <<'PY'
import re
from pathlib import Path
phone = Path('app/SourcesiOS/iOSDetailView.swift').read_text()
tv = Path('app/SourcesTV/DetailView.swift').read_text()
host = Path('app/SourcesTV/RootTabView.swift').read_text()
def block(source, marker):
    start = source.index(marker)
    return source[start:source.index('\n    }', start)]
for detail in [phone, tv]:
    share = block(detail, 'private var titleShareURL:')
    assert 'VortXLink.titleShareURL(type: m.type, id: m.id)' in share
    assert all(x not in share for x in ['Pasteboard', 'm.name', 'UserDefaults', 'library', 'URL(string:'])
for marker in ['private var heroChrome:', 'private var shareChip:']:
    part = block(phone, marker)
    assert 'if let url = titleShareURL' in part and part.count('ShareLink(item: url)') == 1
    assert 'Pasteboard' not in part and 'ShareLink(item: m.name)' not in part
assert tv.count('TVTitleShareChip(url: titleShareURL)') == 2
assert 'link: url.absoluteString' in tv and 'onClose: { sharing = false }' in tv
assert 'recordMeta: nil, isTrailer: true' in phone
assert 'var meta: PlaybackMeta? = nil' in host and 'isTrailer: req.isTrailer' in host
assert 'TrailerRequest.from(meta: m, explicit: true)' in block(phone, 'private func playTrailer(')
assert 'startTrailerAction(m, external: false)' in block(tv, 'private func trailerChip(')
assert 'startTrailerAction(m, external: true)' in block(tv, 'private func trailerChip(')
assert re.search(r'\.onDisappear\s*\{[^{}]*\n\s*retireTrailerAction\(\)', block(tv, 'var body: some View {'))
retire = block(tv, 'private func retireTrailerAction()')
assert 'trailerActionID = UUID()' in retire and 'trailerActionTask?.cancel()' in retire and 'trailerActionTask = nil' in retire
assert 'guard !opened, ownsTrailerAction(action)' in block(tv, 'private func openTrailerInYouTubeApp(')
for text in [block(tv, 'private func playFullTrailerInApp('), block(phone, 'private func playTrailer(')]:
    assert 'await AddonURLGuard.validate(direct, access: .publicNetwork)' in text
assert phone.count('.contextMenu { alternateTrailerAction }') == 2
assert 'PlaybackRequest(url: direct, title: title, isTrailer: true' in block(tv, 'private func playFullTrailerInApp(')
assert 'TrailerRequest.from(meta: m)' in block(tv, 'private func heroTrailerTarget(')
assert 'TrailerRequest.from(meta: m)' in block(phone, 'private var detailNativeTrailerURL:')
print('Apple title controls use only public links and separate manual trailer playback')
PY
