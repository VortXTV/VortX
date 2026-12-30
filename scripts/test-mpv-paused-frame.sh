#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/mpv-paused-frame.XXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors -module-cache-path "$work/modules" \
    app/Tests/MPVPausedFrameTests.swift -o "$work/check"
"$work/check"
