#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d app/build/tv-second.XXXXXX)
trap 'rm -rf "$work"' EXIT
tv=app/SourcesTV/TVPlayerView.swift
# Use the TV menu builder and actual selection handlers with a recording player.
{
    echo 'import Foundation'
    echo 'extension SubtitleFixture {'
    sed -n '/^    private var primarySubtitleTrack:/,/^    }/p; /^    private func secondarySubtitleRows(/,/^    }/p' "$tv" |
        sed 's/^    private /    /'
    echo '    func acceptedRetry(_ choice: SubtitleChoice?, pending: SubtitleChoice? = nil) -> (SubtitleChoice?, Bool) {'
    echo '        var pendingSubtitleReapply = pending, userPickedSubtitle = choice != nil || pending != nil'
    echo '        func captureSubtitleChoice() -> SubtitleChoice { choice ?? .off }'
    sed -n '/^    private func retryLoad(/,/^    }/p' "$tv" | tr ';' '\n' |
        sed -n '/^ *let subtitleChoice = /p; /^ *pendingSubtitleReapply = subtitleChoice$/p; /^ *userPickedSubtitle = /p'
    echo '        return (pendingSubtitleReapply, userPickedSubtitle)'
    echo '    }'
    echo '}'
} > "$work/Rows.swift"
swiftc -swift-version 6 app/Sources/Player/MPVTrack.swift app/Sources/Player/AudioLanguagePolicy.swift \
    app/SourcesShared/SourcePresentationPolicy.swift app/Sources/Player/CaptionMenu.swift app/Tests/TVSecondarySubtitleTests.swift \
    "$work/Rows.swift" -o "$work/test"
"$work/test" "$tv"
