#!/usr/bin/env bash
# Synthetic captions and PCM only. No media from the player or account is opened.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${CUE_TEST_BUILD:-$PWD/app/build}"
mkdir -p "$root"
out=$(mktemp -d "$root/cue-preview.XXXXXX")
trap 'rm -rf "$out"' EXIT
query=app/SourcesShared/SubtitleReferenceNativeQuery.swift
awk '/^    private struct External:/ {exit} {print}' "$query" > "$out/query-values.swift"
printf '}\n' >> "$out/query-values.swift"
printf '(version 1)\n(allow default)\n(deny network*)\n' > "$out/deny-network.sb"
nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -j 1 -num-threads 1 -whole-module-optimization -module-cache-path "$root/modules" \
    "$out/query-values.swift" app/Sources/Player/{MPVTrack,AudioLanguagePolicy}.swift \
    app/SourcesShared/SubtitleTiming{Contract,Math,State,Tools}.swift \
    app/SourcesShared/SubtitleCuePreview{,Panel}.swift \
    app/Tests/SubtitleCuePreviewTests.swift -o "$out/cue-preview"
/usr/bin/sandbox-exec -f "$out/deny-network.sb" "$out/cue-preview" "$out"
