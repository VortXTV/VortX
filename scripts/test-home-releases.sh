#!/bin/bash
# Run the real preview decoder, presentation, local layout and date policy with offline inputs.
set -eu
cd "$(dirname "$0")/.."
root="${HOME_RELEASE_TEST_BUILD_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out=$(mktemp -d "$root/home-releases.XXXXXX")
trap 'rm -rf "$out"' EXIT
s=app/SourcesShared
{
    echo 'import Foundation'
    echo 'import Combine'
    sed -n '/^indirect enum VortxJSON:/,/^}$/p' "$s/VortxResourceBridge.swift"
    sed -n '/^enum LiveTypes /,/^}$/p; /^struct CoreMeta:/,/^}$/p; /^struct CoreLink:/,/^}$/p; /^struct CoreBoardRow:/,/^}$/p' "$s/CoreModels.swift"
    echo 'enum CoreMetaItem {'
    sed -n '/^    struct Credit: Equatable, Sendable {$/,/^    }$/p' "$s/CoreModels.swift"
    echo '}'
    sed -n '/^enum CatalogLayoutKey {/,/^}$/p' "$s/CatalogPreferences.swift"
    sed -n '/^struct HomeCatalogueWindow:/,/^}$/p; /^struct HomeCatalogueDemand {/,/^}$/p' "$s/HomeCatalogueDemand.swift"
    sed -n '/^struct HomeCataloguePresentation {/,/^}$/p' "$s/HomeCatalogueRows.swift"
    sed -n '/^extension CoreMeta: HomeWatchCard/p' "$s/HomeWatchingView.swift"
    sed -n '/^@MainActor final class ProfileStore {/,/^}$/p; /^enum PlaybackMutationTarget:/,/^}$/p' app/Tests/HomeWatchingOwnerTests.swift
    sed -n '/^@MainActor final class HomeCatalogueStore:/,/^}$/p' "$s/HomeCatalogueRows.swift"
    sed -n '/^@MainActor struct HomeWatchRequest:/,/^}$/p; /^@MainActor extension HomeCatalogueStore {/,/^}$/p' "$s/HomeWatchingView.swift"
    sed -n '/^struct HomeReleasePage:/,/^}$/p; /^@MainActor struct HomeReleaseVisit {/,/^}$/p' "$s/HomeReleaseRail.swift"
} > "$out/Models.swift"
{
    cat app/Tests/HomeReleaseAccessTests.swift
    echo 'extension CoreBridge {'
    sed -n '/^    private struct NativeHomeReleaseBoard:/,/^    }$/p; /^    @MainActor var currentHomeReleaseBoard:/,/^    }$/p' "$s/CoreBridge.swift"
    echo '}'
} > "$out/Access.swift"
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 "$out/Models.swift" \
    "$s"/{HomeCatalogueLayout,HomeCatalogueCards,HomeWatching,PortableWatchHistory,ProfileAddonPreferences,HomeProjection,HomeReleases}.swift \
    "$out/Access.swift" app/Tests/HomeCatalogueCardsTests.swift app/Tests/HomeReleaseTests.swift -o "$out/check"
"$out/check"
