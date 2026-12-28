#!/usr/bin/env bash
# Exercise the TV receiver with the production parser and an inert LAN connection.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD/app/build"
if [[ -n "${TV_SUBTITLE_BUILD_DIR:-}" ]]; then root="$TV_SUBTITLE_BUILD_DIR"; fi
mkdir -p "$root"
out=$(mktemp -d "$root/tv-subtitle-transfer.XXXXXX")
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
# Reuse the original private inert network drivers in the same Swift file as the new test.
fixtures = Path("app/Tests/ProfilePickerToolsLANTransferTests.swift").read_text()
drivers = fixtures[:fixtures.index("@MainActor private final class Gate")]
(out/"TransferTests.swift").write_text(drivers + Path("app/Tests/TVSubtitleTransferTests.swift").read_text())
PY
nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete \
  -warnings-as-errors -j 1 -num-threads 1 -target "$(uname -m)-apple-macosx14.0" \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-cache-path "$out/module-cache" \
  -import-objc-header app/SourcesShared/VXLocalLANInterface.h \
  app/SourcesShared/{ProfilePickerToolsTransferPolicy,ProfilePickerToolsTransferPhonePage,ProfilePickerToolsLANTransfer,VXLocalLANAddress}.swift \
  app/SourcesShared/{AddonPairingProtocol,VortXEdgeAuth,SubtitleRequestMetadata,AddonURLGuard,SubtitleAddons}.swift \
  app/Sources/Player/PlainCaptionText.swift \
  app/Tests/AddonSubtitleFileClientFixtures.swift "$out/SubtitleParser.swift" \
  app/SourcesShared/{AddonSubtitleFileClient,PooledSubtitleSelectionPolicy,SubtitleReferenceNativeQuery}.swift \
  "$out/engine-double.swift" app/SourcesShared/{SubtitleTimingContract,SubtitleTimingMath,ViewerSubtitleFile}.swift \
  app/SourcesTV/TVSubtitleTransfer.swift "$out/TransferTests.swift" -o "$out/check"
TMPDIR="$out" /usr/bin/sandbox-exec -f "$out/deny-network.sb" "$out/check"
node --test scripts/tests/tv-subtitle-transfer.test.mjs
