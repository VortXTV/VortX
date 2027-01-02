#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="${OFFLINE_HOME_BUILD_DIR:-app/build/apple-offline-home}"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
shared=app/SourcesShared
# Real source decoding, transport delegate, local archive and download model. The fixture
# omits discovery, live services and the app shell. Its URL protocol handles every request.
{
  echo 'import Foundation'
  sed -n '/^struct PlaybackMeta:/,/^}/p' "$shared/StremioAccount.swift"
  sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreCWItem:/,/^}/p; /^struct CoreLibState:/,/^}/p' "$shared/CoreModels.swift"
  echo 'enum EpisodePlaybackIdentity {'
  sed -n '/^    struct EpisodeNumbers:/,/^    }/p; /^    static func provenEpisodeNumbers(/,/^    }/p; /^    static func usesSeriesLifecycle(/,/^    }/p; /^    static func isEpisodicContext(/,/^    }/p' "$shared/CoreModels.swift"
  echo '}'
  sed -n '/^struct CoreStream: Decodable,/,/^    var id: String {/ { /^    var id: String {/!p; }' "$shared/CoreModels.swift"
  echo '    var id: String { url ?? "" }'
  sed -n '/^    var requestHeaders: \[String: String\]? {/,/^}/p; /^extension CoreStream {/,/^}/p; /^struct CoreStreamBehaviorHints:/,/^}/p; /^struct CoreProxyHeaders:/,/^}/p' "$shared/CoreModels.swift"
  echo 'extension DownloadStore {'
  sed -n '/^    func remove(id: UUID, requiringFile expected: URL?) {/,/^    }/p' "$shared/DownloadStore.swift"
  echo '}'
  sed -n '/^struct AppleDownloadedPlayback {/,/^}/p' "$shared/DownloadStore.swift"
  sed -n '/^extension ServerSavedOriginal {/,/^}/p' "$shared/ServerOriginalStore.swift"
} > "$out/Models.swift"
swiftc -j 1 -target "$(uname -m)-apple-macosx14.0" -swift-version 6 -parse-as-library -warnings-as-errors -D SERVER_ORIGINAL_FIXTURES \
    "$out/Models.swift" "$shared/ReceiverURLPolicy.swift" "$shared/DownloadModels.swift" \
    "$shared/ServerOriginalArchive.swift" "$shared/ServerOriginalTransfer.swift" \
    "$shared/ServerEditionHistory.swift" app/Tests/AppleOfflineHomeTests.swift \
    "$shared/ValueChangeObservation.swift" "$shared/OfflineSource.swift" "$shared/OfflineLibrary.swift" "$shared/OfflineHome.swift" "$shared/DownloadRateLabel.swift" \
    app/Sources/Player/OfflineSaveChoice.swift -o "$out/offline-home"
"$out/offline-home" "$out"
