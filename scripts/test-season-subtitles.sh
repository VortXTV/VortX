#!/usr/bin/env bash
# Exercise the real viewer parser, private file store and season review with local synthetic files.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${SEASON_SUBTITLE_BUILD_DIR:-$PWD/app/build}"
mkdir -p "$root"
out=$(mktemp -d "$root/season-subtitles.XXXXXX")
trap 'rm -rf "$out"' EXIT
printf '(version 1)\n(allow default)\n(deny network*)\n' > "$out/deny-network.sb"
python3 - "$out" <<'PY'
from pathlib import Path
import sys

out = Path(sys.argv[1])
parser = Path("app/Sources/Player/SubtitleCueRenderer.swift").read_text()
start = parser.index("enum SubtitleFileBudget {\n")
end = parser.index("\n/// Downloads external subtitle bytes", start)
(out/"SubtitleParser.swift").write_text("import Foundation\n" + parser[start:end] + "\n")
runner = Path("scripts/test-subtitle-timing-surface.sh").read_text()
engine = runner.split("engine-double.swift\" <<'SWIFT'\n", 1)[1].split("\nSWIFT\n", 1)[0]
(out/"engine-double.swift").write_text(engine)
controls = Path("app/SourcesiOS/DownloadSubtitleControls.swift").read_text()
start = controls.index("@MainActor\nfinal class DownloadSubtitleSession")
end = controls.index("@MainActor\nstruct DownloadSubtitleButton", start)
(out/"Session.swift").write_text("import Foundation\nimport Combine\n" + controls[start:end])
prefs = Path("app/Sources/Player/TrackPreferences.swift").read_text()
start = prefs.index("struct TrackPreferences: Equatable {")
(out/"Preferences.swift").write_text("import Foundation\n" + prefs[start:prefs.index("\n}\n", start) + 3])
PY
nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete \
  -warnings-as-errors -j 1 -num-threads 1 -target "$(uname -m)-apple-macosx14.0" \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-cache-path "$root/module-cache" \
  app/SourcesShared/{AddonPairingProtocol,VortXEdgeAuth,SubtitleRequestMetadata,AddonURLGuard,SubtitleAddons}.swift \
  app/Tests/AddonSubtitleFileClientFixtures.swift app/Sources/Player/PlainCaptionText.swift "$out/SubtitleParser.swift" \
  app/SourcesShared/{AddonSubtitleFileClient,PooledSubtitleSelectionPolicy,SubtitleReferenceNativeQuery}.swift \
  "$out/engine-double.swift" app/SourcesShared/{SubtitleTimingContract,SubtitleTimingMath,ViewerSubtitleFile}.swift \
  "$out/Preferences.swift" app/Sources/Player/{AudioLanguagePolicy,MPVTrack,TrackSelector}.swift \
  app/SourcesiOS/DownloadSubtitleFile.swift app/SourcesShared/SeasonSubtitleBatch.swift \
  app/SourcesShared/SeasonSubtitle{Playback,Editor}.swift app/SourcesShared/AppLanguage.swift \
  "$out/Session.swift" app/Tests/SeasonSubtitlePlaybackFixtures.swift app/Tests/SeasonSubtitleBatchTests.swift -o "$out/check"
TMPDIR="$out" /usr/bin/sandbox-exec -f "$out/deny-network.sb" "$out/check"
