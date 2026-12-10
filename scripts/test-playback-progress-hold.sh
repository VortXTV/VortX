#!/usr/bin/env bash
# Playback progress hold: the exact production PushQueue, compiled alone with its policy tests.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
hold_dir=$(mktemp -d "$PWD/app/build/playback-progress-hold.XXXXXX")
trap 'rm -rf "$hold_dir"' EXIT
node - "$hold_dir/PushQueue.swift" <<'NODE'
const fs = require('node:fs');
const source = fs.readFileSync('app/SourcesShared/NativeForegroundSyncPolicy.swift', 'utf8');
const start = source.indexOf('    struct PushQueue: Equatable {');
const end = source.indexOf('\n    }\n\n', start);
if (start < 0 || end < 0) throw new Error('Missing production PushQueue');
fs.writeFileSync(process.argv[2], 'import Foundation\n\nenum NativeForegroundSyncPolicy {\n' + source.slice(start, end) + '\n    }\n}\n');
NODE
xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors -j 2 \
  "$hold_dir/PushQueue.swift" app/Tests/PlaybackProgressHoldTests.swift -o "$hold_dir/progress-hold"
"$hold_dir/progress-hold"
