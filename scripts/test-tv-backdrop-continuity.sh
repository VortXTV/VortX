#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
scratch=$(mktemp -d app/build/tv-backdrop.XXXXXX)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
    app/SourcesShared/AppleCWLaunchInventory.swift app/Tests/AppleCWLaunchInventoryTests.swift -o "$scratch/cw-inventory"
"$scratch/cw-inventory"
detail=app/SourcesTV/DetailView.swift
shared=app/SourcesTV/SharedUI.swift
if grep -Fq '.id(hero.id)' "$shared"; then
    echo 'Focused art still discards the decoded frame on every title change' >&2
    exit 1
fi
if ! grep -Fq 'releaseDecodedImages(reason: "player", keepingStills: true)' app/SourcesTV/VortXTVApp.swift; then
    echo 'A player that opens no longer empties the poster caches, or takes the next episode still with them' >&2
    exit 1
fi
{
    cat app/Tests/TVBackdropImageCacheTests.swift
    for card in Poster Landscape; do
        echo "@MainActor final class ${card}Card: ShownCard {"
        sed -n "/^struct ${card}Art: View {/,/^}\$/p" "$shared" | sed -n '/^    private func load(.*) async {$/,/^    }$/p' \
            | sed 's/private func/func/'
        echo '}'
    done
    echo '@MainActor func promptStill(_ preview: NextEpisode) -> NSImage? {'
    sed -n '/^            if let url = preview\.artwork, let image = /,/ {$/p' app/SourcesShared/EpisodeEndControls.swift
    echo '                return image
            }
            return nil
        }'
} > "$scratch/ImageCache.swift"
xcrun swiftc -parse-as-library -warnings-as-errors app/SourcesShared/PosterImageLoader.swift \
    app/SourcesShared/HeroArtworkQualityPolicy.swift app/SourcesShared/ArtworkFallbackPolicy.swift \
    "$scratch/ImageCache.swift" -o "$scratch/image-cache"
"$scratch/image-cache"
{
    echo 'import Foundation'
    echo 'import Combine'
    sed -n '/^struct TVBackdropRequest:/,/^}$/p; /^@MainActor final class TVBackdropFrame</,/^}$/p' "$detail"
    sed -n '/^struct FocusedHero:/,/^}$/p; /^@MainActor struct TVArtworkAccess {/,/^}$/p' "$shared"
    sed -n '/^private func metahubLogo(/,/^}$/p; /^@MainActor final class FocusedItemModel:/,/^}$/p; /^private struct AddonMetaResponse:/,/^}$/p' "$shared" \
        | sed 's|FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)\[0\]|URL(fileURLWithPath: CommandLine.arguments[1])|'
    sed -n '/^@MainActor struct TVPosterReturn</,/^}$/p' app/SourcesTV/BrowseGridView.swift
    sed -n '/^@MainActor$/,/^}$/p' app/SourcesShared/TabScrollToTop.swift
    echo 'enum RatingPresentationPolicy {'
    sed -n '/^    static func imdb(/,/^    }/p; /^    static func imdbToken(/,/^    }/p; /^    static func mergingIMDbLine(/,/^    }/p' app/SourcesShared/VortXRatings.swift
    echo '}'
    cat app/Tests/TVBackdropContinuityTests.swift
} > "$scratch/Continuity.swift"
xcrun swiftc -parse-as-library -warnings-as-errors "$scratch/Continuity.swift" \
    app/SourcesShared/{ArtworkFallbackPolicy,BrowseRendering,HeroArtworkQualityPolicy}.swift app/Tests/BusyTaskPool.swift -o "$scratch/continuity"
"$scratch/continuity" "$scratch"
xcrun swiftc -frontend -parse "$detail" "$shared" app/SourcesTV/BrowseGridView.swift \
    app/SourcesTV/DiscoverView.swift app/SourcesTV/LibraryView.swift app/SourcesTV/HomeView.swift app/SourcesTV/LiveView.swift
