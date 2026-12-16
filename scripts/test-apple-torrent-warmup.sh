#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d app/build/torrent-warmup.XXXXXX)
echo "Torrent warm-up test artefacts $work"
inputs=(app/SourcesShared/StreamingServerConnectionPolicy.swift app/SourcesShared/OwnerHistoryExactJSON.swift
        app/SourcesShared/TorrentWarmup.swift app/Tests/TorrentWarmupTests.swift)
hosts=(app/Sources/PlayerScreen.swift app/SourcesTV/TVPlayerView.swift)
shasum -a 256 "${inputs[@]}" "${hosts[@]}" > "$work/inputs.before.sha256"
nice -n 15 /usr/bin/xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization \
  -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  "${inputs[@]}" -o "$work/check"
"$work/check" | tee "$work/test.log"
/usr/bin/xcrun swiftc -frontend -parse "${hosts[@]}"
shasum -a 256 "${inputs[@]}" "${hosts[@]}" > "$work/inputs.after.sha256"
cmp "$work/inputs.before.sha256" "$work/inputs.after.sha256"
