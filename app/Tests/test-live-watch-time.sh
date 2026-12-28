#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/live-watch.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 6 -warnings-as-errors SourcesShared/{LiveGuide,LiveTVPreferences,LiveWatchTime}.swift \
    Tests/LiveWatchTimeTests.swift -o "$work/live-watch"
"$work/live-watch"
