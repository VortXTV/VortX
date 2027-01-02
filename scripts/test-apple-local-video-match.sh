#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:?Pass a dedicated scratch directory}"
mkdir -p "$out"
shared=app/SourcesShared
{
    echo 'import AVFoundation'
    echo 'import Foundation'
    echo 'enum SyntheticMovie {'
    sed -n '/^    static func syntheticMovie(/,/^    }/p' app/Tests/AppleOfflineHomeTests.swift
    echo '}'
    sed -n '/^struct CoreCWItem:/,/^}/p; /^struct CoreLibState:/,/^}/p' "$shared/CoreModels.swift"
    sed -n '/^struct PlaybackMeta:/,/^@main/{ /^@main/!p; }' app/Tests/DownloadDiskTests.swift
    echo 'enum OfflineSource {'
    sed -n '/^    static func safeTitle(/,/^    }/p; /^    static func permits(_ meta:/,/^    }/p' "$shared/OfflineSource.swift"
    echo '}'
    echo 'enum MacExternalDownloadTransfer {'
    sed -n '/^    nonisolated static func directoryHasMarker(/,/^    }/p' "$shared/MacExternalDownloadTransfer.swift"
    echo '}'
    sed -n '/^enum StreamRanking /,/^@main/{ /^@main/!p; }' app/Tests/PrivatePlaybackSessionTests.swift |
        sed 's/^struct CoreStream {/struct CoreStream: Decodable, Sendable, Equatable { var ytId: String?/'
    # Exercise actual decoder, provider, stale-load and episode-parent guards.
    sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreMetaItem:/,/^}/p; /^struct CoreMetaBehaviorHints:/,/^}/p;
        /^struct CoreLink:/,/^}/p; /^struct CoreVideo:/,/^}/p; /^extension Array where Element == CoreVideo {/,/^}/p;
        /^extension ISO8601DateFormatter {/,/^}/p; /^struct CoreResourceRequest:/,/^}/p;
        /^struct CoreResourcePath:/,/^}/p; /^enum CoreLoadable</,/^}/p; /^extension CoreLoadable: Sendable/p;
        /^struct CoreMetaSelection:/,/^}/p; /^struct CoreMetaEntry:/,/^}/p' "$shared/CoreModels.swift"
    cat <<'SWIFT'
enum ProfileStore {
    static func activeDisabledAddons() -> Set<String> { ["disabled"] }
    static func activeAddonOrder(accountOrder: [String]) -> [String] { accountOrder }
}
enum ProfileAddonPreferencesPolicy { static func identity(_ value: String) -> String { value } }
enum VortXSyncManager { static let appliedAddonOrder = [String]() }
struct CoreMetaDetails: Decodable {
    let selected: CoreMetaSelection?
    let metaItems: [CoreMetaEntry]
SWIFT
    sed -n '/^    var meta: CoreMetaItem? { preferredMetadata/p;
        /^    var selectedMetaID:/p; /^    private var preferredMetadata:/,/^    }/p;
        /^    var advisoryMetadata:/,/^    }/p' "$shared/CoreModels.swift"
    echo '}'
} > "$out/Models.swift"
flags=(-j 1 -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library)
sources=(
    "$out/Models.swift" "$shared/DownloadModels.swift" "$shared/DownloadDisk.swift" "$shared/DownloadDiskCopy.swift"
    "$shared/PrivatePlaybackSession.swift" "$shared/ReceiverURLPolicy.swift" "$shared/FullscreenPlaybackGate.swift"
    "$shared/LocalVideoRepairView.swift" "$shared/ValueChangeObservation.swift" "$shared/LocalVideoRepairSession.swift"
    "$shared/LocalVideoMatch.swift" app/Tests/LocalVideoRepairTests.swift
)
swiftc "${flags[@]}" -target "$(uname -m)-apple-macosx14.0" "${sources[@]}" \
    app/Tests/LocalVideoMatchTests.swift -o "$out/check-local-match"
"$out/check-local-match" "$out"
if [[ "${2:-}" == "--platforms" ]]; then
    for platform in iphoneos appletvos; do
        case "$platform" in
            iphoneos) target=arm64-apple-ios16.0 ;;
            appletvos) target=arm64-apple-tvos18.0 ;;
        esac
        swiftc "${flags[@]}" -typecheck -target "$target" -sdk "$(xcrun --sdk "$platform" --show-sdk-path)" "${sources[@]}"
        echo "PASS isolated $target"
    done
fi
