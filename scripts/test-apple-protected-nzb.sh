#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/protected-nzb.XXXXXX)
nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete \
  -warnings-as-errors -j 1 -num-threads 1 -target "$(uname -m)-apple-macosx14.0" \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-cache-path "$out/modules" \
  -D VORTX_PROTECTED_CONTROL_TEST app/SourcesShared/OwnerHistoryExactJSON.swift \
  app/SourcesShared/ProtectedNzbControl.swift app/Tests/ProtectedNzbControlTests.swift \
  -o "$out/protected-control"
"$out/protected-control"
bash scripts/test-apple-nzb-operation.sh --protected
