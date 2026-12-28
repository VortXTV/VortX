#!/usr/bin/env bash
set -euo pipefail
# Offline state, decoder and media fixtures. The shared screen and renderer
# checks live alongside the other platform checks in test-live-guide-views.sh.
cd "$(dirname "$0")/.."
root="${LIVE_MULTIVIEW_TEST_DIR:-app/build}"
mkdir -p "$root"
work="$(mktemp -d "$root/live-multiview.XXXXXX")"
trap 'rm -rf "$work"' EXIT
check() {
    local test="$1"
    shift
    xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library "$@" "app/Tests/$test.swift" -o "$work/$test"
    "$work/$test"
}
check LiveViewerLeaseTests app/SourcesShared/LiveViewerLease.swift
check LiveMultiviewSessionTests app/SourcesShared/{LiveViewerLease,FullscreenPlaybackGate,LiveMultiviewSession}.swift
check LiveMultiviewPlaybackTests app/SourcesShared/LiveMultiviewPlayback.swift
{
    echo 'import Foundation'
    echo 'enum CoreMeta {'
    sed -n '/^    struct LiveAllowance: /,/^    }$/p' app/SourcesShared/CoreModels.swift
    echo '}'
    sed -n '/^struct CoreDescriptor:/,/^    var isProtected:/p' app/SourcesShared/CoreModels.swift
    echo '}'
    sed -n '/^extension CoreDescriptor {/,/^}/p; /^struct CoreDescriptorFlags:/,/^}/p;
            /^struct CoreManifest:/,/^}/p; /^struct CoreManifestBehaviorHints:/,/^}/p;
            /^struct CoreManifestResource:/,/^}/p; /^struct CoreManifestCatalog:/,/^}/p' app/SourcesShared/CoreModels.swift
} > "$work/allowance.swift"
check LiveMultiviewDirectTests "$work/allowance.swift" app/SourcesShared/{ThemeFileJSON,LiveResponsePermissions,LiveMultiviewDirect}.swift
check LiveMultiviewMediaTests "$work/allowance.swift" app/SourcesShared/{ThemeFileJSON,LiveResponsePermissions,LiveMultiviewDirect,LiveMultiviewMedia}.swift \
    app/SourcesShared/JSProviders/{JSProviderURLPolicy,PinnedHTTPClient}.swift

for file in app/SourcesiOS/iOSLiveView.swift app/SourcesTV/LiveView.swift; do
    grep -Fq 'LiveMultiviewButton()' "$file" || { echo "Missing multiview in $file"; exit 1; }
done
require() {
    grep -Fq "$2" "app/SourcesShared/LiveMultiview$1.swift" || { echo "Missing $1 wiring for $2"; exit 1; }
}
for source in View Player Grid Media; do
    require "$source" '#if !CINEMA_UI_SMOKE_RENDERER'
done
require View '.platformFullScreenPlayerCover(item: $request)'
require View '.fullScreenCover(item: $request)'
require View '.onExitCommand(perform: back)'
require View 'access.allowsAlternatives'
require View 'access.catalogue?.id == catalogueID'
require View 'access.permitsAlternative(channel)'
require View 'if phase != .active { close() }'
require View 'session.close()'
require Grid '.vortxSelfFocusButton()'
require Grid 'accessibilityLabel'
require Player 'asset.load(.isPlayable, .hasProtectedContent)'
require Player 'item.duration.isIndefinite'
require Player 'gateway.stop()'
require Player 'player.replaceCurrentItem(with: nil)'
require Player 'player.allowsExternalPlayback = false'
require Media 'PinnedHTTPClient.stream('
if grep -En 'URLSession|loadEnginePlayer|loadMeta\(|recordOpened\(|confirmPlayback\(|\.onHover|\.onFocusChange|UserDefaults|\.buttonStyle\(\.plain\)' \
    app/SourcesShared/LiveMultiview*.swift; then
    echo 'Multiview must stay separate from single-channel playback, tracking and speculative loads.'
    exit 1
fi
echo 'Multiview platform, playback and lifecycle wiring passed'
