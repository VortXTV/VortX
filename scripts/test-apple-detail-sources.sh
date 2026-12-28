#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d "$PWD/app/build/apple-detail-sources.XXXXXX")
printf 'Detail sources fixture %s\n' "$out"
shared=app/SourcesShared
{
  printf '%s\n' 'import Foundation'
  sed -n '/^struct CoreResourcePath:/,/^}/p; /^struct CoreMetaSelection:/,/^}/p' "$shared/CoreModels.swift"
  sed -n '/^struct MetaLoadTarget:/,/^}/p' "$shared/BatchMetaSlotPolicy.swift"
} > "$out/Selection.swift"
status=0
for source in app/SourcesiOS/iOSDetailView.swift app/SourcesTV/DetailView.swift; do
  surface=$(basename "$source" .swift)
  # Exercise the real refresh and debounce time. The fixture replaces the UI and network.
  {
    sed -n '1,/^    \/\/ BEGIN DETAIL METHODS$/p' app/Tests/AppleDetailSourcesTests.swift
    sed -n '/^    @State private var langChipsKey/p; /^    private static let langChipsDebounceMs/p; /^    private func refreshLanguageChips() {$/,/^    }/p' "$source" | sed 's/@State private var langChipsKey/var langChipsKey/'
    sed -n '/^    \/\/ END DETAIL METHODS$/,$p' app/Tests/AppleDetailSourcesTests.swift
  } > "$out/$surface.swift"
  xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
    -module-cache-path "$out/cache" "$out/Selection.swift" \
    "$out/$surface.swift" -o "$out/$surface"
  "$out/$surface" "$surface" || status=1
done
exit "$status"
