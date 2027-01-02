#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${CW_DISPLAY_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out="$(mktemp -d "$root/cw-display.XXXXXX")"
trap 'rm -rf "$out"' EXIT
export TMPDIR="$out"
check() {
    local test="$1"
    shift
    swiftc -swift-version 6 -parse-as-library -warnings-as-errors -j 1 -module-cache-path "$root/cache" \
        "$@" "app/Tests/$test.swift" -o "$out/$test"
    "$out/$test"
}
policy=(app/SourcesShared/{ReleaseAgenda,ContinueWatchingDisplay}.swift)
check ContinueWatchingDisplayTests "${policy[@]}"
# Run the real title, episode and provider-hint decoders with an inert trailer input.
{
    echo 'import Foundation'
    echo 'struct CoreStream: Decodable, Equatable, Sendable { let ytId: String? }'
    sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreMetaItem:/,/^}/p; /^struct CoreMetaBehaviorHints:/,/^}/p; /^struct CoreLink:/,/^}/p; /^struct CoreVideo:/,/^}/p; /^extension Array where Element == CoreVideo {/,/^}/p; /^extension ISO8601DateFormatter {/,/^}/p' app/SourcesShared/CoreModels.swift
    sed -n '/^extension CWAirInventory {/,/^}/p' app/SourcesShared/ContinueWatchingDisplayView.swift
} > "$out/Metadata.swift"
check ContinueWatchingInventoryTests "${policy[@]}" "$out/Metadata.swift"
check ContinueWatchingDisplayWiringTests
