#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d app/build/source-order.XXXXXX)
echo "Apple source order evidence $out"
compile=(nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete
  -warnings-as-errors -j 1 -num-threads 1 -whole-module-optimization
  -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$out/modules")
"${compile[@]}" app/SourcesShared/RemoteConfig.swift app/Tests/RemoteConfigValidationTests.swift -o "$out/flags"
"$out/flags"
node scripts/extract-ranking-cache-fixtures.cjs "$PWD" > "$out/Models.swift"
sed '/^@main/,$d;s/^private func /func /' app/Tests/RankingCacheConcurrencyTests.swift >> "$out/Models.swift"
sources=(app/SourcesShared/RankingMemo.swift app/SourcesShared/StreamRanking.swift
    app/SourcesShared/UsenetReleaseMemory.swift app/SourcesShared/SourceTitleMatch.swift
    app/SourcesShared/UsenetStreamValidation.swift app/SourcesShared/SourceSettlementPolicy.swift
    app/Sources/Player/AudioLanguagePolicy.swift app/Tests/SourceOrderComparisonTests.swift
    app/SourcesShared/OwnerHistoryExactJSON.swift app/SourcesShared/SourceOrderComparison.swift "$out/Models.swift")
if [[ -n "${VORTX_FFI_HEADER:-}${VORTX_FFI_LIBRARY:-}" ]]; then
  [[ -f "$VORTX_FFI_HEADER" && -f "$VORTX_FFI_LIBRARY" ]]
  cp "$VORTX_FFI_HEADER" "$out/vortx_ffi.h"
  printf '%s\n' 'module VortxEngine { header "vortx_ffi.h" export * }' > "$out/module.modulemap"
  # The ranking fixture links the native ABI without the embedded server dependencies.
  sources+=(-D VORTX_NO_EMBEDDED_SERVER -I "$out" app/SourcesShared/VortxNativeRuntime.swift "$VORTX_FFI_LIBRARY")
else
  sed '/^import VortxEngine$/d;/^struct VortxCABI: /,$d' app/SourcesShared/VortxNativeRuntime.swift > "$out/Runtime.swift"
  sources+=("$out/Runtime.swift")
fi
"${compile[@]}" "${sources[@]}" -o "$out/order"
if [[ -n "${VORTX_FFI_LIBRARY:-}" ]]; then
  DYLD_LIBRARY_PATH="$(dirname "$VORTX_FFI_LIBRARY")" "$out/order"
else
  "$out/order"
fi
model=app/SourcesShared/SourceListModel.swift
grep -Fq 'isFeatureOn("sourceOrderComparison", default: false)' app/SourcesShared/SourceOrderComparison.swift
grep -Fq 'SourceOrderComparison.admission(for: cache, rankedHashes: sample.cachedHashes) == comparisonOwner' "$model"
for token in 'SourceOrderComparison.admission(' 'observeOrder:' \
  'SourceOrderComparison.start(' 'stillOwnsCurrentContext(core: core)' 'report.diagnostic'; do
  grep -Fq "$token" "$model" || { echo "Missing source list integration $token"; exit 1; }
done
