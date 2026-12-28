#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="${1:-app/build/discover-draws}"
mkdir -p "$work"
s=app/SourcesShared
# Use the production decoder, page identity, legacy filters and viewer gate.
# Only the account and storage are in-memory collaborators.
{
    sed '/^@main/,$d' app/Tests/RecommendationFeedbackTests.swift
    python3 -IB scripts/apple-discover-fixtures.py "$work/Models.swift"
    cat "$work/Models.swift"
    sed -n '/^struct CoreBoardRow:/,/^}$/p' "$s/CoreModels.swift"
    sed -n '/^enum ForYouGenre:/,/^}$/p; /^enum ForYouEra:/,/^}$/p' "$s/ForYouInterests.swift"
    echo 'struct HomeReleases {'
    sed -n '/^    .*static func timestamp(_ text:/,/^    }$/p' "$s/HomeReleases.swift"
    echo '}'
    sed -n '/^enum RandomPickPolicy {/,/^    struct EpisodeSource:/{ /^    struct EpisodeSource:/!p; }' "$s/RandomPickPolicy.swift"
    echo '}'
    cat app/Tests/DiscoverDrawTests.swift
} > "$work/DiscoverFixtures.swift"
swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
    "$s/RecommendationFeedback.swift" "$s/DiscoverDraws.swift" "$s/DiscoverShelves.swift" "$s/PickTogether.swift" "$s/AddonDisplayText.swift" "$work/DiscoverFixtures.swift" \
    -o "$work/DiscoverDrawTests"
"$work/DiscoverDrawTests"
# A restrictive query cannot walk additional catalogue pages via a last visible cell.
for surface in app/SourcesTV/DiscoverView.swift app/SourcesiOS/iOSRootView.swift; do
    grep -q 'DiscoverFilterEditor(' "$surface"
    grep -q 'DiscoverPickButton(' "$surface"
    test "$(grep -c 'permitsAutomaticPaging' "$surface")" -ge 2
done
grep -q '"vortx.local.discoverDraws.v1."' "$s/DevicePlaybackMemory.swift"
echo 'PASS Apple surfaces use shared actions, manual paging and profile purge'
