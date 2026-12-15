#!/usr/bin/env bash
# Shared Home catalog key fixture (test-fixtures/catalog-key.json) on Apple. Android runs the same
# fixture in com.vortx.android.profile.CatalogKeyFixtureTest.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d "$PWD/app/build/catalog-key-fixture.XXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -warnings-as-errors -D PORTRAIT_ADAPTIVE_LAYOUT_CONTRACT_ONLY \
    app/SourcesShared/CatalogPreferences.swift app/SourcesShared/ProfileDiscoveryPreferences.swift \
    app/SourcesShared/ContinueWatchingPreferences.swift app/SourcesShared/TabBarPrefs.swift \
    app/Tests/CatalogKeyFixtureTests.swift \
    -o "$work/catalog-key-fixture"
CATALOG_KEY_FIXTURE_DEFAULTS="$work/defaults" "$work/catalog-key-fixture"
