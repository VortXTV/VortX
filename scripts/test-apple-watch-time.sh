#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="${WATCH_TIME_BUILD_DIR:-app/build/apple-watch-time}"
mkdir -p "$out"
shared=app/SourcesShared
# Compile the actual persisted record, queue grouping, runtime parsers and identity policy.
{
  echo 'import Foundation'
  sed -n '/^indirect enum VortxJSON:/,/^}/p' "$shared/VortxResourceBridge.swift"
  sed -n '/^struct PlaybackMeta:/,/^}/p' "$shared/StremioAccount.swift"
  sed -n '/^enum LiveTypes /,/^}/p; /^struct CoreCWItem:/,/^}/p; /^struct CoreLibState:/,/^}/p; /^struct CoreMeta:/,/^}/p; /^struct CoreLink:/,/^}/p' "$shared/CoreModels.swift"
  echo 'struct CoreMetaItem { let id, type: String; let runtime: String?'
  sed -n '/^    var runtimeSeconds: Double? {/,/^    }/p; /^    struct Credit: Equatable, Sendable {/,/^    }/p' "$shared/CoreModels.swift"
  echo '}'
  echo 'extension CoreMeta {'
  sed -n '/^    var previewRuntimeMinutes: Int? {/,/^    }/p' "$shared/CatalogPreferences.swift"
  echo '}'
  echo 'enum EpisodePlaybackIdentity {'
  sed -n '/^    struct EpisodeNumbers:/,/^    }/p; /^    static func provenEpisodeNumbers(/,/^    }/p; /^    static func usesSeriesLifecycle(/,/^    }/p; /^    static func isEpisodicContext(/,/^    }/p' "$shared/CoreModels.swift"
  echo '}'
  sed -n '/^struct DownloadGroup:/,/^}/p' "$shared/DownloadStore.swift"
  sed -n '/^extension WatchTimePlan {/,/^}/p; /^struct DownloadTimeQuery:/,/^}/p' "$shared/WatchTimeControls.swift"
  echo 'extension WatchTimeInventory {'
  sed -n '/^    func groupedDownloads(/,/^    }/p; /^    func readyDownloads(/,/^    }/p' "$shared/DownloadStore.swift"
  echo '}'
} > "$out/Models.swift"
sources=("$out/Models.swift" "$shared/DownloadModels.swift" "$shared/WatchTimePlan.swift" "$shared/DownloadTrip.swift" app/Tests/AppleWatchTimeTests.swift app/Tests/AppleDownloadTripTests.swift)
swiftc -j 1 -swift-version 6 -warnings-as-errors -parse-as-library "${sources[@]}" -o "$out/watch-time"
"$out/watch-time"
