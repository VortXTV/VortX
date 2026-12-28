#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=${1:-app/build}
mkdir -p "$scratch"
out=$(mktemp -d "$scratch/scenes.XXXXXXXX")
trap 'rm -rf "$out"' EXIT
out=$(cd "$out" && pwd -P)
swift=(nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete
  -warnings-as-errors -j 1 -num-threads 1 -whole-module-optimization)
"${swift[@]}" app/Sources/Player/SkipSegments.swift app/Sources/Player/SceneCarePolicy.swift \
  app/Tests/PlayerSceneCareTests.swift -o "$out/test"
SCENE_CARE_FIXTURE="$out/scene-care-defaults" "$out/test"
"${swift[@]}" app/Sources/Player/{SkipSegments,SceneCarePolicy,PlayerSceneCare}.swift \
  app/Tests/PlayerSceneCareSessionTests.swift -o "$out/session"
SCENE_CARE_FIXTURE="$out/scene-care-defaults" "$out/session"
# The same validated local binding as the player, with no engine, credentials or network.
python3 - "$out/binding.swift" <<'PY'
from pathlib import Path
import sys
shared = Path("app/SourcesShared")
json = (shared / "VortxResourceBridge.swift").read_text()
profiles = (shared / "VortxNativeProfiles.swift").read_text()
def block(text, start):
    a = text.index(start)
    return text[a:text.index("\n    }", a) + 6]
parts = ["import Foundation", json[json.index("indirect enum VortxJSON:"):json.index("\nstruct VortxResourceRequest:")],
         "enum VortxNativeError: Error { case invalidSnapshot }", "enum VortxNativeProfiles {"]
for symbol in ["    struct ExpectedAccountBinding:", "    static func expectedBinding(", "    private static func validUID(",
               "    private static func validateTransactionID(", "    private static func validateAccount("]:
    parts.append(block(profiles, symbol))
parts.append("}")
Path(sys.argv[1]).write_text("\n".join(parts))
PY
"${swift[@]}" app/Sources/Player/{SkipSegments,SceneCarePolicy,SceneCareRoster}.swift "$out/binding.swift" \
  app/Tests/SceneCareRosterTests.swift -o "$out/roster"
SCENE_CARE_FIXTURE="$out/scene-care-defaults" "$out/roster"
