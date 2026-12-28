#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
build_root="${HOME_WATCH_TEST_BUILD_ROOT:-$PWD/app/build}"
mkdir -p "$build_root"
out=$(mktemp -d "$build_root/home-watching.XXXXXX")
trap 'rm -rf "$out"' EXIT
{
    echo 'import Foundation'
    echo 'import Combine'
    sed -n '/^@MainActor final class HomeCatalogueStore:/,/^}/p' app/SourcesShared/HomeCatalogueRows.swift
    sed -n '/^@MainActor struct HomeWatchRequest:/,/^}/p; /^@MainActor extension HomeCatalogueStore {/,/^}/p; /^@MainActor struct HomeWatchSnapshot {/,/^}/p' app/SourcesShared/HomeWatchingView.swift
    sed -n '/^indirect enum VortxJSON:/,/^}/p' app/SourcesShared/VortxResourceBridge.swift
} > "$out/Models.swift"
sed -n '/^    private func openDetails(_ item: CoreCWItem)/,/^    }/p; /^    private func resumeOfflineDownload(/,/^    }/p' app/SourcesTV/HomeView.swift | sed 's/^    private func /    func /' > "$out/Actions.swift"
for platform in SourcesTV/HomeView SourcesiOS/iOSRootView; do
    sed -n '/guard let route = snapshot.detail(for: item)/,/homeSurpriseRoute = route/p' "app/$platform.swift" | sed '1d' > "$out/${platform##*/}.swift"
done
sed -e "/runner inserts the shipping actions/r $out/Actions.swift" \
    -e "/Insert the tvOS Recent/r $out/HomeView.swift" \
    -e "/Insert the iOS and Mac Recent/r $out/iOSRootView.swift" app/Tests/HomeWatchingRaceTests.swift > "$out/Race.swift"
swiftc -swift-version 6 -warnings-as-errors -j 1 "$out/Models.swift" \
    app/SourcesShared/{HomeCatalogueLayout,PortableWatchHistory,HomeWatching}.swift \
    app/Tests/{HomeWatchingTests,HomeWatchingOwnerTests}.swift "$out/Race.swift" -o "$out/check"
"$out/check"
