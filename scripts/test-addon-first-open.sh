#!/usr/bin/env bash
# First-open add-on recovery: the CoreBridge/SourceListModel wiring contract, the Source Index contribution
# receipt classification, and the TorBox Search owner (session-terminal dead host, breaker-first settlement,
# inactive cleared contributor, one shared URLSession). No network, account or engine is touched.
# The settlement and re-dispatch policies run in scripts/test-episode-source-isolation.sh; the native
# admission and leg scheduling run in scripts/test-native-metadata-admission.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
node scripts/check-addon-first-open-recovery.cjs "$PWD"
mkdir -p app/build
out=$(mktemp -d "$PWD/app/build/addon-first-open.XXXXXX")
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/SourceIndexContract.swift app/Tests/SourceIndexContributionReceiptTests.swift \
  -o "$out/contribution-receipt"
"$out/contribution-receipt"
xcrun swiftc -D SOURCE_INDEX_IDENTITY_TESTING -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/SourceIndexContract.swift app/SourcesShared/SourceIndexIdentity.swift \
  app/SourcesShared/ProviderCircuitBreaker.swift app/SourcesShared/TorBoxSearchSource.swift \
  app/Tests/TorBoxIdentityBoundaryTests.swift -o "$out/torbox-identity-boundary"
"$out/torbox-identity-boundary"
rm -rf "$out"
