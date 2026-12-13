#!/usr/bin/env bash
# libmpv prefetch handoff contracts: the arm gate, the arming and disarming command order against a fake mpv
# recorder, the replace handoff, the cap state machine, the end-of-file dedupe, the frozen arm record and its
# age limit, the end-of-episode route, the handoff line's prefetch label, the source wiring in the controller and
# the players, and the premature-end evidence of a kept-open file (compiled exactly as the release workflow does).
# Unit and source checks only; nothing is built or launched.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
mkdir -p app/build
build_dir="$(mktemp -d app/build/binge-prefetch-handoff.XXXXXX)"
trap 'rm -rf "$build_dir"' EXIT

xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/VXProbeRedaction.swift app/SourcesShared/BingeHandoffTrace.swift \
  app/Sources/Player/StreamRequestHeaderPolicy.swift app/SourcesShared/BoundedRangeWarmup.swift \
  app/SourcesShared/PreparedTransportPolicy.swift app/SourcesShared/BingePrefetchHandoff.swift \
  app/Tests/BingePrefetchHandoffTests.swift -o "$build_dir/handoff"
"$build_dir/handoff"

xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/BingePrefetchHandoffWiringTests.swift -o "$build_dir/wiring"
"$build_dir/wiring" "$repo_root"

xcrun swiftc -swift-version 6 -strict-concurrency=complete -parse-as-library \
  app/SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift app/Tests/PlaybackCompletionEvidenceTests.swift \
  -o "$build_dir/completion"
"$build_dir/completion"
