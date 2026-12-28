#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="${1:-app/build/profile-preference-copy}"
mkdir -p "$scratch"
shared=app/SourcesShared
# Isolate the actual roster, wire projection and persistence code from the player and UI.
sed -n '1,/^\/\/\/ Process-local selection facts/{ /^\/\/\/ Process-local selection facts/!p; }' "$shared/Profiles.swift" > "$scratch/UserProfile.swift"
{
    echo 'import Foundation'
    sed -n '/^indirect enum VortxJSON:/,/^}/p' "$shared/VortxResourceBridge.swift"
    sed -n '/^enum VortxNativeError:/,/^}/p' "$shared/VortxNativeRuntime.swift"
    echo 'struct VortxNativeHostPreferences {'
    sed -n '/^    struct Edit: Sendable {/,/^    }/p' "$shared/VortxNativeHostPreferences.swift"
    echo '}'
    sed -n '/^enum VortxNativeProfiles {/,/^    static func expectedBinding(/{ /^    static func expectedBinding(/!p; }; /^    static func expectedBinding(/,/^    }/p; /^    static func rebindAction(/,/^    }/p; /^    static func project(state:/,$p' "$shared/VortxNativeProfiles.swift"
} > "$scratch/Projection.swift"
{
    echo 'extension AdultPreviewFixture {'
    sed -n '/^    @MainActor func isUnrestrictedActiveAdult(/,/^    }/p' "$shared/CoreBridge.swift"
    echo '}'
} > "$scratch/Adult.swift"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 \
    "$scratch/Adult.swift" "$scratch/UserProfile.swift" "$scratch/Projection.swift" "$shared"/{ProfileAddonPreferences,TabBarPrefs,ContinueWatchingPreferences,ProfileDiscoveryPreferences,HomeCatalogueLayout,ProfilePreferenceCopy}.swift \
    app/Tests/ProfilePreferenceCopyTests.swift -o "$scratch/check-copy"
"$scratch/check-copy"
