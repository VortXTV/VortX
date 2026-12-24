#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d "$PWD/app/build/realtime-reconnect.XXXXXX")
trap 'rm -rf "$work"' EXIT
# Compile only the production timer policy. No account, engine or socket is involved.
sed -n '/^struct RealtimeReconnectBackoff {/,/^}/p' app/SourcesShared/NativeForegroundSyncPolicy.swift > "$work/Backoff.swift"
test -s "$work/Backoff.swift" || { echo "Missing realtime reconnect policy" >&2; exit 1; }
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "$work/Backoff.swift" app/Tests/RealtimeReconnectTests.swift -o "$work/tests"
"$work/tests"
