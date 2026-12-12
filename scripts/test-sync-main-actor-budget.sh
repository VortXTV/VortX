#!/usr/bin/env bash
# Main-actor budget of one account-file sync of a 1.9 MB document. Checks every main-actor step reports an
# Instruments interval (Points of Interest), then times the production code of each step and prints the
# numbers. SDK-free: no engine, no network, no simulator.
set -euo pipefail
cd "$(dirname "$0")/.."

# Each step marks itself, so a profile of a real device shows which one holds the main thread.
check_interval() {
    local file=$1 name=$2
    grep -q "signposter.withIntervalSignpost(\"$name\")" "app/SourcesShared/$file" || {
        echo "missing $name interval in $file" >&2
        exit 1
    }
}
check_interval VortXSyncCrypto.swift SyncOpen
check_interval VortXSyncCrypto.swift SyncSeal
check_interval VortxProfileOverlayWitness.swift SyncParse
check_interval OwnerHistoryExactJSON.swift SyncExactParse
check_interval VortxNativeProfileEditHost.swift SyncBaselines

mkdir -p app/build
budget_dir=$(mktemp -d "$PWD/app/build/sync-main-actor-budget.XXXXXX")
trap 'rm -rf "$budget_dir"' EXIT
# VortxJSON sits beside the engine resource bridge, which needs the engine module; take the enum alone.
{
    printf '%s\n' 'import Foundation'
    sed -n '/^indirect enum VortxJSON: /,/^}$/p' app/SourcesShared/VortxResourceBridge.swift
} > "$budget_dir/VortxJSON.swift"
# UserProfile and its stored preferences, taken as the persistence harness takes them.
sed -n '1,/^\/\/\/ The profile roster and the active selection\./{ /^\/\/\/ The profile roster and the active selection\./!p; }' \
    app/SourcesShared/Profiles.swift > "$budget_dir/UserProfile.swift"
{
    printf '%s\n' 'import Foundation'
    sed -n '/^struct ProfileDiscoveryPreferences: /,/^}$/p' app/SourcesShared/ProfileDiscoveryPreferences.swift
} > "$budget_dir/Discovery.swift"
# The production baselines function on its own; its host type needs the whole engine session.
{
    printf '%s\n' 'import Foundation' 'import os' 'enum BaselinesUnderTest {'
    printf '%s\n' '    typealias Baselines = [String: [String: VortxJSON]]'
    sed -n '/^    private static let signposter = /p' app/SourcesShared/VortxNativeProfileEditHost.swift
    sed -n '/^    static func baselines(_ profiles: \[UserProfile\]) throws -> Baselines {$/,/^    }$/p' \
        app/SourcesShared/VortxNativeProfileEditHost.swift
    printf '%s\n' '}'
} > "$budget_dir/Baselines.swift"
grep -q 'static func baselines' "$budget_dir/Baselines.swift" || { echo "baselines not found" >&2; exit 1; }

# Optimised, as the app ships.
xcrun swiftc -O -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    app/SourcesShared/VortXSyncCrypto.swift app/SourcesShared/VortxProfileOverlayWitness.swift \
    app/SourcesShared/OwnerHistoryExactJSON.swift app/SourcesShared/ProfileAddonPreferences.swift \
    "$budget_dir/VortxJSON.swift" "$budget_dir/UserProfile.swift" "$budget_dir/Discovery.swift" \
    "$budget_dir/Baselines.swift" app/Tests/SyncMainActorBudgetTests.swift -o "$budget_dir/budget"
"$budget_dir/budget"
