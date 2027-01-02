#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
layout_test_dir=$(mktemp -d "$PWD/app/build/cinema-rail-layout.XXXXXX")
xcrun swiftc -parse-as-library -warnings-as-errors app/SourcesShared/CinemaRailLayout.swift app/Tests/CinemaRailLayoutTests.swift -o "$layout_test_dir/rail-layout"
"$layout_test_dir/rail-layout"
xcrun swiftc -parse-as-library -warnings-as-errors app/SourcesShared/CinemaPreviewSynopsis.swift app/Tests/CinemaPreviewSynopsisTests.swift -o "$layout_test_dir/synopsis"
"$layout_test_dir/synopsis"
xcrun swiftc -parse-as-library -warnings-as-errors app/SourcesShared/EpisodeReturnIdentityPolicy.swift app/Tests/EpisodeReturnIdentityPolicyTests.swift -o "$layout_test_dir/episode-return"
"$layout_test_dir/episode-return"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    app/SourcesShared/EpisodeReturnIdentityPolicy.swift app/SourcesShared/PlaybackNavigationOwner.swift \
    app/Tests/PlaybackNavigationOwnerTests.swift -o "$layout_test_dir/navigation-owner"
"$layout_test_dir/navigation-owner"
# Drive the tvOS presenter with real Combine subscriptions, excluding the offline-only download entry point.
{
    echo 'import Combine'
    echo 'import Foundation'
    sed -n '/^final class PlayerPresenter: ObservableObject {/,/^}/p' app/SourcesTV/RootTabView.swift |
        sed '/^    @MainActor func presentDownloaded(/,/^    }$/d'
} > "$layout_test_dir/PlayerPresenter.swift"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    app/SourcesShared/EpisodeReturnIdentityPolicy.swift "$layout_test_dir/PlayerPresenter.swift" \
    app/Tests/TVPlayerPresenterTests.swift -o "$layout_test_dir/player-presenter"
"$layout_test_dir/player-presenter"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    app/SourcesShared/EpisodeEngineBindingRequest.swift app/Tests/EpisodeEngineBindingRequestTests.swift \
    -o "$layout_test_dir/engine-binding"
"$layout_test_dir/engine-binding"
swift app/Tests/MacSettingsShellContractTests.swift
swift app/Tests/CinemaNativePresentationContractTests.swift
