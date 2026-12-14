#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/segment-health.XXXXXX)
echo "Apple segment health evidence $out"
compile=(nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete
  -warnings-as-errors -j 1 -num-threads 1 -whole-module-optimization
  -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$out/modules")
"${compile[@]}" app/SourcesShared/NativeTransportPolicy.swift app/SourcesShared/UsenetNodeClient.swift \
    app/Tests/UsenetNodeClientIntegrationTests.swift -o "$out/transport"
"$out/transport"
"${compile[@]}" app/SourcesShared/RemoteConfig.swift app/Tests/RemoteConfigValidationTests.swift -o "$out/flags"
"$out/flags"
