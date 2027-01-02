#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/episode-detail-trailers.XXXXXX)
cleanup_episode_detail_fixture() {
    for file in "$out/Models.swift" "$out/test"; do
        if [[ -f "$file" ]]; then unlink "$file"; fi
    done
    rmdir "$out"
}
trap cleanup_episode_detail_fixture EXIT

# Decode the actual add-on model and type-check the episode overlay against the
# shipping preview inputs. Stop at the player boundary. No network or decoder.
python3 - "$out/Models.swift" <<'PY'
from pathlib import Path
import sys
shared = Path('app/SourcesShared')
with Path(sys.argv[1]).open('w') as out:
    print('import SwiftUI', file=out)
    def include(name, markers):
        source = (shared / (name + '.swift')).read_text()
        for marker in markers:
            start = source.index(marker)
            print(source[start:source.index('\n}', start) + 2], file=out)
    include('CoreModels', ['enum LiveTypes {', 'struct CoreMetaItem:', 'struct CoreMetaBehaviorHints:',
        'struct CoreLink:', 'struct PlayerLoadToken:', 'struct PlayerLoadProvenanceState:', 'struct CoreVideo:',
        'extension Array where Element == CoreVideo {', 'extension ISO8601DateFormatter {',
        'enum EpisodePlaybackIdentity {', 'struct CoreStream:', 'struct CoreStreamBehaviorHints:',
        'struct CoreProxyHeaders:', 'extension CoreStream {'])
    include('AppleCWSeasonRolloverPolicy', ['struct AppleCWSeriesEpisode:', 'struct AppleCWSeriesInventory:',
        'enum AppleCWSeriesRefreshResult:', 'enum AppleCWSeriesTerminalDecision:', 'enum AppleCWSeriesTerminalPolicy {'])
    locks = (shared / 'LiveStationLocks.swift').read_text()
    start = locks.index('    static func permitsTrailer(')
    print('@MainActor enum LiveStationPrivacy {', locks[start:locks.index('\n    }', start) + 6], '}', sep='\n', file=out)
    layer = (shared / 'TrailerAutoplayView.swift').read_text()
    print(layer[:layer.index('\n', layer.index('    var height: CGFloat'))], file=out)
    print('    var body: some View { EmptyView() }\n}', file=out)
PY
sed -n '/^struct EpisodeScores:/,/^}$/p' app/SourcesShared/VortXRatings.swift |
    sed '/^    var ratings: MDBListRatings {/,/^    }/d' >> "$out/Models.swift"
swiftc -j 2 -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    "$out/Models.swift" app/SourcesShared/{EpisodeNavigator,EpisodeDetailPage,EpisodeDetailTrailer,ReducedMotion,VisualEffects,TrailerRequest,UsenetStreamValidation}.swift \
    app/Tests/{ProviderResourceHostStubs,EpisodeDetailTrailerTests}.swift -o "$out/test"
"$out/test"
