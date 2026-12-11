#!/usr/bin/env bash
# PlayerScreen tick state: the production tick ledger, its forwarding properties and the leaf clocks,
# extracted verbatim (access control only) and compiled with the value types they forward to.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
tick_dir=$(mktemp -d "$PWD/app/build/player-tick-state.XXXXXX")
trap 'rm -rf "$tick_dir"' EXIT
node - "$tick_dir/PlayerTickFixture.swift" <<'NODE'
const fs = require('node:fs');
const source = fs.readFileSync('app/Sources/PlayerScreen.swift', 'utf8');
function block(start, end) {
  const a = source.indexOf(start);
  if (a < 0) throw new Error('Missing production declaration: ' + start.trim());
  if (source.indexOf(start, a + start.length) >= 0) throw new Error('Ambiguous production declaration: ' + start.trim());
  const b = source.indexOf(end, a);
  if (b < 0) throw new Error('Unterminated production declaration: ' + start.trim());
  return source.slice(a, b + end.length);
}
const leaves = ['private final class PlaybackBufferClock', 'private final class SeekHoverPreview']
  .map(start => block(start, '\n}\n'));
const ledger = block('    private final class PlayerTickLedger', '\n    }\n');
const forwarders = ['completionEvidence', 'watchedDwell', 'lastRawTimePos', 'lastRawTimePosOwner',
  'lastRawTimePosMountGeneration', 'autoSkipCountdown', 'bufferedTime', 'hoverPreviewTime', 'hoverPreviewRatio']
  .map(name => block(`    private var ${name}: `, '\n    }\n'));
const unprivate = text => text.replace(/\b(?:fileprivate|private) (?=(?:final )?(?:class|struct|enum|func|var|let))/g, '');
const fixture = `import Combine
import Foundation

${unprivate(leaves.join('\n'))}
@MainActor
struct PlayerTickFixture {
    @ProbeState var tickLedger = PlayerTickLedger()
    @ProbeState var autoSkipCountdownShown = AutoSkipCountdownState()
    @ProbeState var bufferClock = PlaybackBufferClock()
    @ProbeState var seekHoverPreview = SeekHoverPreview()
${unprivate(ledger)}
${unprivate(forwarders.join('\n'))}
}
`;
fs.writeFileSync(process.argv[2], fixture);
NODE
xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors -j 2 \
  "$tick_dir/PlayerTickFixture.swift" app/Tests/PlayerTickStateTests.swift \
  app/Sources/Player/SkipSegments.swift app/Sources/Player/PlayerTickPresentation.swift \
  app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift app/SourcesShared/WatchedPlaybackDwell.swift \
  -o "$tick_dir/player-tick-state"
"$tick_dir/player-tick-state"
