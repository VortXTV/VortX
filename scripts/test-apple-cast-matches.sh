#!/bin/bash
# Exercise the real preview decoder, admission, and matching logic with offline inputs.
set -eu
cd "$(dirname "$0")/.."
root="${CAST_MATCH_TEST_BUILD_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out=$(mktemp -d "$root/cast-matches.XXXXXX")
trap 'rm -rf "$out"' EXIT
s=app/SourcesShared
{
    echo 'import Foundation'
    echo 'import Combine'
    echo 'import CoreFoundation'
    sed -n '/^struct LocalizedMeta:/,/^}/p' "$s/LocalizedMetadata.swift"
    sed -n '/^enum CatalogueAdmission {/,/^}$/p' "$s/PickTogether.swift"
    sed -n '/^indirect enum VortxJSON:/,/^}$/p' "$s/VortxResourceBridge.swift"
    sed -n '/^enum LiveTypes {/,/^}$/p; /^struct CoreMeta:/,/^}$/p; /^struct CoreLink:/,/^}$/p; /^struct CoreBoardRow:/,/^}$/p' "$s/CoreModels.swift"
    echo 'enum CoreMetaItem {'
    sed -n '/^    struct Credit: Equatable, Sendable {$/,/^    }$/p' "$s/CoreModels.swift"
    sed -n '/^    private struct CreditRows:/,/^    }$/p' "$s/CoreModels.swift"
    echo '    struct Detail: Decodable {
        private let cast, director: CreditRows?
        var names: [String] { cast?.rows.map(\.name) ?? [] }
        var directors: [String] { director?.rows.map(\.name) ?? [] }
    }
}'
    sed -n '/^enum CatalogLayoutKey {/,/^}$/p' "$s/CatalogPreferences.swift"
    sed -n '/^struct HomeCatalogueWindow:/,/^}$/p; /^struct HomeCatalogueDemand {/,/^}$/p' "$s/HomeCatalogueDemand.swift"
    sed -n '/^struct HomeCataloguePresentation {/,/^}$/p' "$s/HomeCatalogueRows.swift"
    sed -n '/^extension CoreMeta: HomeWatchCard/p' "$s/HomeWatchingView.swift"
    sed -n '/^@MainActor final class ProfileStore {/,/^}$/p; /^enum PlaybackMutationTarget:/,/^}$/p' app/Tests/HomeWatchingOwnerTests.swift
    sed -n '/^@MainActor final class HomeCatalogueStore:/,/^}$/p' "$s/HomeCatalogueRows.swift"
    sed -n '/^@MainActor struct HomeWatchRequest:/,/^}$/p; /^@MainActor extension HomeCatalogueStore {/,/^}$/p' "$s/HomeWatchingView.swift"
    sed -n '/^@MainActor struct CastMatchVisit {/,/^}$/p; /^struct CastMatchRoute {/,/^}$/p' "$s/CastMatchView.swift"
    sed -n '/^@MainActor enum CastMatchCredits {/,/^}$/p' "$s/CastMatchView.swift"
    echo 'enum TMDBClient {'
    sed -n '/^    struct CastMember: Identifiable, Hashable {/,/^    }$/p; /^    struct CreditsResult:/p; /^    static func credits(imdbID:/,/^    }$/p' "$s/TMDBClient.swift"
    echo '}'
} > "$out/Models.swift"
{
    sed '/^@MainActor enum HomeReleaseAccessTests/,$d' app/Tests/HomeReleaseAccessTests.swift
    echo 'extension CoreBridge {'
    sed -n '/^    private struct NativeHomeReleaseBoard:/,/^    }$/p; /^    @MainActor var currentHomeReleaseBoard:/,/^    }$/p' "$s/CoreBridge.swift"
    echo '}'
} > "$out/Access.swift"
cat > "$out/filmOrders.json" <<'JSON'
[{"name":"Example","films":[{"imdb":"tt9000021","tmdb":992,"title":"First","year":2010,"story":1},{"imdb":"tt9000022","tmdb":993,"title":"Second","year":2011,"story":2}]}]
JSON
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 "$out/Models.swift" \
    "$s"/{AddonDisplayText,HomeCatalogueLayout,HomeWatching,PortableWatchHistory,ProfileAddonPreferences,HomeProjection,HomeReleases,FilmWatchOrders}.swift \
    "$out/Access.swift" "$s/CastMatches.swift" app/Tests/{CastMatchesTests,CastMatchAdmissionTests}.swift -o "$out/check"
"$out/check"
