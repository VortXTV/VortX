#!/usr/bin/env bash
# Feed the native descriptor projection into the shelf's real bridge, selector and wire reader.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d "$PWD/app/build/tv-shelf-catalog.XXXXXX")
trap 'rm -rf "$out"' EXIT
shared=app/SourcesShared
bridge="$shared/CoreBridge.swift"
writer=app/SourcesTV/TopShelfSnapshotWriter.swift
models="$shared/CoreModels.swift"
facade="$shared/VortxNativeCoreFacade.swift"
{
    echo 'import Foundation'
    sed -n '/^indirect enum VortxJSON:/,/^}$/p; /^struct VortxResourceAddon:/,/^}$/p' "$shared/VortxResourceBridge.swift"
    for type in CoreCtx CoreProfile CoreDescriptorFlags CoreManifest CoreManifestBehaviorHints CoreManifestResource \
                CoreManifestCatalog CoreMeta CoreLink CoreBoardRow CoreBoardState CoreSearchSelected CoreCatalogPage \
                CoreResourceRequest CoreResourcePath; do
        sed -n "/^struct $type:/,/^}$/p" "$models"
    done
    sed -n '/^enum LiveTypes /,/^}$/p' "$models"
    echo 'enum CoreMetaItem {'
    sed -n '/^    struct Credit: Equatable, Sendable {$/,/^    }$/p' "$models"
    echo '}'
    sed -n '/^enum CoreLoadable</,/^}$/p; /^extension CoreLoadable: Sendable/p' "$models"
    sed -n '/^struct CoreDescriptor:/,/^    var isProtected:/p' "$models"
    echo '}'
    echo 'func enabledContext(_ registry: [VortxResourceAddon]) -> VortxJSON {
        let lock = NSRecursiveLock(), resourceRegistryValid = true'
    sed -n '/^        let descriptors = .*resourceRegistryValid ? registry :/p' "$facade"
    echo '    return .object(["profile": .object(["addons": .array(descriptors)])])
    }'
    echo 'extension CoreBridge {'
    sed -n '/^    private struct NativeShelfCatalogBoard:/,/^    }$/p; /^    private static func catalogKey(/,/^    }$/p' "$bridge"
    sed -n '/^    @MainActor private var currentShelfBoard:/,/^    #endif/{ /^    #endif/!p; }' "$bridge"
    echo '}'
    echo 'extension ShelfWriter {'
    sed -n '/^    private struct CatalogAccess:/,/^    }$/p; /^    private struct ShelfParts:/,/^    }$/p' "$writer"
    for method in ownsComposition builtInCatalogs catalogCandidate commonItems genreLine bounded; do
        sed -n "/^    private static func $method(/,/^    }$/p" "$writer"
    done
    echo '}'
    cat app/Tests/TVShelfCatalogTests.swift
} > "$out/Fixture.swift"
nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    "$shared/TopShelfSnapshot.swift" "$shared/TopShelfPlan.swift" "$shared/ProfileAddonPreferences.swift" \
    "$shared/HomeCatalogueLayout.swift" "$out/Fixture.swift" -o "$out/check"
"$out/check" "$out"
