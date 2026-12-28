#!/usr/bin/env bash
# All offers, profiles, loads and metadata are synthetic. No app process or login is involved.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${TRACK_REGION_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out=$(mktemp -d "$root/track-regions.XXXXXX")
trap 'rm -rf "$out"' EXIT
printf '(version 1)\n(allow default)\n(deny network*)\n' > "$out/no-network.sb"
# Compile the real preferences without the app's diagnostics and renderer dependencies.
awk 'BEGIN {print "import Foundation"} /^struct TrackPreferences: Equatable / {p=1} p {print} p && /^}/ {exit}' \
    app/Sources/Player/TrackPreferences.swift > "$out/Preferences.swift"
{
    echo 'import Foundation'
    echo 'enum NetworkShareCaptionSelection {'
    sed -n '/^    static func preferred(/,/^    }$/p' app/Sources/Player/NetworkShareCaptionSelection.swift
    echo '}'
} > "$out/ShareSelection.swift"
nice -n 15 xcrun swiftc -parse-as-library -j 1 -num-threads 1 -whole-module-optimization \
    -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -module-cache-path "$root/module-cache" -target "$(uname -m)-apple-macosx14.0" \
    app/Sources/Player/{AudioLanguagePolicy,ProfileTrackOptions,MPVTrack,TrackSelector,MultiAudioPolicy,VortXRemuxBuffer}.swift \
    app/SourcesShared/NetworkShares.swift "$out/ShareSelection.swift" "$out/Preferences.swift" app/Tests/TrackRegionTests.swift -o "$out/check"
TMPDIR="$out" /usr/bin/sandbox-exec -f "$out/no-network.sb" "$out/check"

awk 'BEGIN {print "import Foundation"} /^struct AddonSubtitle: Identifiable/ {p=1} p {print} p && /^}/ {exit}' \
    app/SourcesShared/SubtitleAddons.swift > "$out/AddonSubtitle.swift"
profile_sources=(app/Sources/Player/{AudioLanguagePolicy,MPVTrack,TrackSelector,AutomaticCaptionChoice,PlayerAutomaticCaptionChoice,ProfileTrackOptions,ProfileTrackSettings}.swift
    "$out/Preferences.swift" "$out/AddonSubtitle.swift" app/Tests/TrackProfileBoundaryTests.swift)
nice -n 15 xcrun swiftc -parse-as-library -j 1 -num-threads 1 -whole-module-optimization \
    -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -module-cache-path "$root/module-cache" -target "$(uname -m)-apple-macosx14.0" \
    "${profile_sources[@]}" -o "$out/viewer"
TMPDIR="$out" /usr/bin/sandbox-exec -f "$out/no-network.sb" "$out/viewer"
