#!/usr/bin/env bash
# Runs the shelf writer's own picture pass, its waiting and its private keeping against real folders.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out=$(mktemp -d "$PWD/app/build/top-shelf-wide-pass.XXXXXX")
trap 'rm -rf "$out"' EXIT
writer=app/SourcesTV/TopShelfSnapshotWriter.swift
{
    cat app/Tests/TopShelfWidePassTests.swift
    echo 'extension TopShelfSnapshotWriter {'
    {
        sed -n '/^    @MainActor private static var wideTask: /,/^    private static let wideWaitSettleDelay/p' "$writer"
        sed -n '/^    private enum WideClaim: /,/^    \/\/\/ Whether a pass for /p' "$writer"
        sed -n '/^    @MainActor private final class WideBackgroundLease {/,/^    }$/p' "$writer"
        for name in prepareForHome refreshPendingPublication pruneSignerWideFolder storedWide isStoredWideFile \
                    preparedWideDirectory wideFilesNamed wideFilesInUse currentWideHolder shelterWide returnShelteredWide \
                    previewMoved holdsWidePass resumeWidePass startWidePass cancelWidePass cancelWide ownsWide isCurrentWide \
                    claimWideFetch releaseWideFetch commitWideFetch decorationSource isFailedWide noteFailedWide wideStep \
                    claimWhenFree fetchAndCommit fetchWithinBudget warmWideArtwork finishWidePass publishEmpty; do
            grep -q "static func $name(" "$writer" || { echo "missing $name" >&2; exit 1; }
            grep -B1 "^    \(private \)\{0,1\}static func $name(" "$writer" | grep -q '@MainActor' && echo '    @MainActor'
            sed -n "/^    \(private \)\{0,1\}static func $name(/,/^    }$/p" "$writer"
        done
        echo '    @MainActor'
        sed -n '/^    static func removeLeftoverWideArt() {/p' "$writer"
        echo '    @MainActor'
        sed -n '/^    private static var widePassWait: /,/^    }$/p; /^    private static var chargedMB: /p' "$writer"
        # The two halves of a composition, as far as they concern wide pictures.
        echo '    @MainActor static func compose(_ slots: [TopShelfPlan.WideSlot], gate: TopShelfPlan.Gate) {
        let profiles = ProfileStore.shared
        let owner = profiles.activeID?.uuidString ?? ""'
        sed -n '/^        if let previous = wideFolderOwner, previous != owner {/p' "$writer"
        sed -n '/^        let holder = currentWideHolder(profiles)$/,/^        }$/p' "$writer"
        echo '        let parts = ShelfParts(slots: slots, profileID: profiles.activeID, gate: gate)'
        sed -n '/^        wideFolderOwner = owner$/,/^        wideHolder = holder$/p' "$writer"
        echo '        lastComposition = parts
        composeAndPublish(parts, ignoreCooldown: false)
    }
    @MainActor static func composeAndPublish(_ parts: ShelfParts, ignoreCooldown: Bool) {
        compositions += 1
        guard let container = TopShelfSnapshot.containerURL, !parts.slots.isEmpty else { return }
        let directory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
        let stored = parts.slots.map { storedWide(for: $0, in: directory) }
        let sameSlots = lastWideSlots == parts.slots'
        sed -n '/^        let storedFilesPresent = /,/^    }$/p' "$writer"
    } | sed -e 's/^    \(@MainActor \)\{0,1\}private /    \1/' -e 's/TopShelfSnapshot\.containerURL/Device.container/g' -e 's/TopShelfSnapshot\.appGroupSource/Device.group/g' \
            -e 's/TopShelfSnapshot\.clearWideArtworkCache()/Device.clearShared()/g' \
            -e 's/FileManager\.default\.urls(for: \.cachesDirectory, in: \.userDomainMask)\.first/Device.caches/' \
            -e 's/\(wideWaitSettleDelay: TimeInterval\) = 2$/\1 = 0.05/'
    echo '}'
} > "$out/Fixture.swift"
nice -n 15 xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    app/SourcesShared/TopShelfSnapshot.swift app/SourcesShared/TopShelfPlan.swift \
    app/SourcesShared/FullscreenPlaybackGate.swift app/SourcesTV/TopShelfWideShelter.swift \
    "$out/Fixture.swift" -o "$out/check"
"$out/check" "$out"
