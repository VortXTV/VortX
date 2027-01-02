#!/usr/bin/env bash
# Main-actor budget of one account-file sync of a 1.9 MB document. Checks every main-actor step reports an
# Instruments interval (Points of Interest) where the sync runs it, then times the production code of each step
# and prints the numbers. SDK-free: no engine, no network, no simulator.
set -euo pipefail
cd "$(dirname "$0")/.."

# Each step is marked where the sync runs it, so a profile of a real device shows which one holds the main thread.
check_step() {
    local file=$1 pattern=$2 expected=$3 found
    found=$(grep -cF -- "$pattern" "app/SourcesShared/$file" || true)
    [[ $found -eq $expected ]] || {
        echo "expected $expected of $pattern in $file, found $found" >&2
        exit 1
    }
}
check_step VortXSyncManager.swift 'VortxSyncSignpost.interval("SyncOpen"' 1
check_step VortXSyncManager.swift 'VortxSyncSignpost.interval("SyncParse"' 1
# Decode each carrier once in the existing response worker. Only initial seeds have no prior read.
check_step VortXSyncManager.swift 'VortxSyncSignpost.carrier(' 0
check_step VortXSyncManager.swift 'await checkedWebsiteEdits(' 3
check_step VortXSyncManager.swift 'await self.checkedWebsiteEdits(' 1
check_step VortXSyncManager.swift 'nativeWebsiteEvents(' 2
check_step VortXSyncManager.swift 'nativeWebsiteAddonEvents(' 2
check_step VortXSyncManager.swift 'try await LegacyArchiveWorker.shared.website(bytes)' 1
check_step VortXSyncManager.swift 'try await LegacyArchiveWorker.shared.project(sourcePlaintext, validated: validated)' 1
check_step VortXSyncManager.swift 'sourcePlaintext: documentBytes, cloudAuthority: cloudAuthority, carriers: carriers)' 1
check_step VortXSyncManager.swift 'sourcePlaintext: documentBytes, cloudAuthority: cloudAuthority, carriers: carriers, validated: website)' 1
check_step VortXSyncManager.swift 'sourcePlaintext: originalPlaintext, cloudAuthority: cloudAuthority, carriers: carriers)' 2
check_step VortXSyncManager.swift 'sourcePlaintext: hostBytes, cloudAuthority: cloudAuthority, carriers: nil)' 1
check_step VortXSyncManager.swift 'try await LegacyArchiveWorker.shared.bootstrap(hostBytes)' 1
check_step VortxNativeOwnerHistoryIngress.swift 'VortxSyncSignpost.carrier(' 2
check_step VortXSyncCrypto.swift 'interval("SyncConvert")' 1
check_step VortXSyncManager.swift 'VortxSyncSignpost.interval("SyncExactParse"' 0
check_step VortxNativeOwnerHistoryIngress.swift 'VortxSyncSignpost.interval("SyncExactParse"' 2
check_step VortXSyncManager.swift 'VortxNativeOwnerHistoryIngress.seed(' 2
check_step VortXSyncManager.swift 'await VortxNativeOwnerHistoryIngress.shared.read(pt, decode: Self.decodeDecryptedSyncDocument)' 1
check_step VortXSyncManager.swift 'let schemaBytes = received.exactSlices?.schema' 1
check_step VortXSyncManager.swift 'read: received.preparedLegacy' 2
check_step VortXSyncManager.swift 'VortxSyncSignpost.interval("SyncSeal"' 1
# Profile baselines only ever run for a sync merge, so that step marks itself.
check_step VortxNativeProfileEditHost.swift 'withIntervalSignpost("SyncBaselines", id: signposter.makeSignpostID())' 1
# Shared helpers also serve restore, repair and owner history work, some of it off the main actor, so they carry no
# sync interval. Every interval has its own ID: the shared exclusive ID can pair intervals that overlap on two
# threads wrongly.
for shared in VortXSyncCrypto.swift VortxProfileOverlayWitness.swift OwnerHistoryExactJSON.swift; do
    for name in SyncOpen SyncSeal SyncParse SyncExactParse SyncBaselines; do
        check_step "$shared" "\"$name\"" 0
    done
done
unpaired=$(grep -rn 'withIntervalSignpost(' app/SourcesShared | grep -v 'id: signposter.makeSignpostID()' || true)
[[ -z $unpaired ]] || { echo "intervals without their own ID:" >&2; echo "$unpaired" >&2; exit 1; }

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

# Exercise the same legacy-document preparation as receive and export. Only the
# fixture owns the account, selection, playback target and publication sinks.
{
    printf '%s\n' 'import Foundation' 'import CryptoKit' 'import os'
    sed -n '/^enum VortxNativeError: /,/^}$/p' app/SourcesShared/VortxNativeRuntime.swift
    printf '%s\n' 'enum Keychain {'
    sed -n '/^    static let fallbackKeyPrefix = /p; /^    static let invalidationKeyPrefix = /p' app/SourcesShared/Keychain.swift
    printf '%s\n' '}'
    sed -n '/^enum SettingsBackup {/,/^    static func decodeDomain(/p; /^    static func decodeDomain(/,/^    }$/ { /^    static func decodeDomain(/!p; }' app/SourcesShared/SettingsBackup.swift
    printf '%s\n' '}' 'enum VortxRawHostRegister {'
    sed -n '/^    static let maximumClock:/p' app/SourcesShared/VortxNativeHostFieldMutation.swift
    printf '%s\n' '}' 'enum VortxNativeHostPreferences {'
    sed -n '/^    static let maxClock:/p' app/SourcesShared/VortxNativeHostPreferences.swift
    printf '%s\n' '}'
    sed -n '/^enum VortxNativeWatchlist {/,/^    static func value(_ entry:/p; /^    static func value(_ entry:/,/^    }$/ { /^    static func value(_ entry:/!p; }' app/SourcesShared/VortxNativeWatchlist.swift
    printf '%s\n' '}' 'enum VortxNativeProfileEditHost {'
    sed -n '/^    static func events(/,/^    }$/p; /^    static func validateSource(/,/^    }$/p; /^    static func valueHash(/,/^}$/p' app/SourcesShared/VortxNativeProfileEditHost.swift
    printf '%s\n' 'enum VortxNativeWebsiteAddonEdits {'
    sed -n '/^    static let maximum/p; /^    private static let lastSafeArchive/p; /^    static func events(/,/^    }$/p; /^    static func validateSource(/,/^    }$/p; /^    static func validateIncomingIdentities(/,/^    }$/p' app/SourcesShared/VortxNativeWebsiteAddonEdits.swift
    printf '%s\n' '}' 'enum VortXSyncManager {'
    sed -n '/^    nonisolated private static func decodeDecryptedSyncDocument(/,/^    }$/p; /^    nonisolated private static func nativeWebsiteEvents(/,/^    }$/p; /^    nonisolated private static func nativeWebsiteAddonEvents(/,/^    }$/p' app/SourcesShared/VortXSyncManager.swift | sed 's/nonisolated private static/nonisolated static/'
    printf '%s\n' '}' 'extension MergeBudget {'
    sed -n '/^    private static let nativeExportKeys = /,+1p; /^    private func nativeLegacyConversionDigest(/,/^    }$/p; /^    static func resolveRoster(/,/^    }$/p; /^    private func checkedWebsiteEdits(/,/^    }$/p; /^    private actor LegacyArchiveWorker {$/,/^    }$/p; /^    private func checkedLegacyRead</,/^    }$/p; /^    private actor LegacyWatchlistReader {$/,/^    }$/p; /^    private func nativeLegacyWatchlists(/,/^    }$/p' app/SourcesShared/VortXSyncManager.swift | sed 's/    private /    /'
    printf '%s\n' '}'
} > "$budget_dir/MergeBudget.swift"

# Optimised, as the app ships.
xcrun swiftc -O -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    app/SourcesShared/VortXSyncCrypto.swift app/SourcesShared/VortxProfileOverlayWitness.swift \
    app/SourcesShared/OwnerHistoryExactJSON.swift app/SourcesShared/VortxNativeOwnerHistoryIngress.swift app/SourcesShared/ProfileAddonPreferences.swift \
    "$budget_dir/VortxJSON.swift" "$budget_dir/UserProfile.swift" "$budget_dir/Discovery.swift" \
    app/SourcesShared/NativeForegroundSyncPolicy.swift app/SourcesShared/ProfileRosterSyncPolicy.swift \
    app/SourcesShared/VortxNativeBootstrapArchive.swift "$budget_dir/MergeBudget.swift" \
    "$budget_dir/Baselines.swift" app/Tests/SyncMainActorBudgetTests.swift -o "$budget_dir/budget"
"$budget_dir/budget"
