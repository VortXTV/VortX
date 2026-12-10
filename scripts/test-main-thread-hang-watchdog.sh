#!/usr/bin/env bash
# Main-thread hang watchdog: pure policy tests, then the production observers on a real main run loop.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
hang_dir=$(mktemp -d "$PWD/app/build/main-thread-hang.XXXXXX")
trap 'rm -rf "$hang_dir"' EXIT
flags=(-swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors -j 2)
xcrun swiftc "${flags[@]}" app/SourcesShared/MainThreadHangPolicy.swift \
  app/Tests/MainThreadHangPolicyTests.swift -o "$hang_dir/policy"
"$hang_dir/policy"
xcrun swiftc "${flags[@]}" app/SourcesShared/MainThreadHangPolicy.swift app/SourcesShared/MainThreadHangWatchdog.swift \
  app/Tests/MainThreadHangWatchdogRuntimeTests.swift -o "$hang_dir/runtime"
"$hang_dir/runtime" idle
"$hang_dir/runtime" blocked
