#!/usr/bin/env bash
# Subtitle timing surfaces (design section 7, tasks A5 to A10).
#
# 1. The timing coordinator against a fake player: the real adapter, contract, math, machine, seam, scope,
#    saved timings and hand tools, compiled with app/SourcesShared/SubtitleTimingCoordinator.swift (and its
#    port and support files) and app/Tests/SubtitleTimingCoordinatorTests.swift plus
#    app/Tests/SubtitleTimingToolCoordinatorTests.swift, app/Tests/SubtitleTimingCoordinatorLifecycleTests.swift
#    (rule 1b and the end of playback) and app/Tests/SubtitleTimingSettingTests.swift (the
#    "Automatic subtitle timing" setting, task A10, read through the real TrackPreferences struct copied out
#    of app/Sources/Player/TrackPreferences.swift) and app/Tests/SubtitleCandidateFallbackTests.swift (the
#    quiet candidate check of design S4, task A8: app/SourcesShared/SubtitleCandidateFallback.swift with the
#    real language rule and the real AddonSubtitle and PooledSubtitle structs copied out of their files), run
#    under a network-denying sandbox with a private defaults file inside this runner's temporary build folder.
# 2. The source contract of both player surfaces (app/Tests/SubtitleTimingSurfaceContractTests.swift).
# 3. A viewer's own subtitle file (design S6, task A9): app/SourcesShared/ViewerSubtitleFile.swift and the drop
#    copy rule (app/Sources/Player/ViewerSubtitleDropCopy.swift) with the real parser span of
#    SubtitleCueRenderer.swift and the real local source, compiled with
#    app/Tests/ViewerSubtitleFileTests.swift and run under the same network-denying sandbox.
# 4. The Apple TV line picker's Siri Remote, VoiceOver and keyboard search (app/Sources/Player/
#    SubtitleLinePickerRemote.swift over the real picker) and its wiring in TVPlayerView.swift
#    (app/Tests/SubtitleLinePickerRemoteTests.swift).
# 5. The twins check (scripts/tests/test_subtitle_timing_twins.py).
# No app build, simulator, device, engine or network.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

fail() { echo "FAIL $*" >&2; exit 1; }
host_arch=$(uname -m)
host_sdk=$(xcrun --sdk macosx --show-sdk-path)
mkdir -p app/build
out=$(mktemp -d app/build/subtitle-timing-surface.XXXXXX)
trap 'rm -rf "$out"' EXIT

# The ephemeral native runtime the adapter's default resolver opens refuses to open: no engine is reached.
cat > "$out/engine-double.swift" <<'SWIFT'
import Foundation

struct VortxCABI {}
struct SurfaceEngineDoubleCannotAnswer: Error {}

final class VortxNativeRuntime {
    init(abi: VortxCABI, ownerID: String, ownerName: String) throws { throw SurfaceEngineDoubleCannotAnswer() }
    func close() -> Bool { true }
    func resolve(_ request: String) throws -> String { throw SurfaceEngineDoubleCannotAnswer() }
}
SWIFT
printf '(version 1)\n(allow default)\n(deny network*)\n' > "$out/deny-network.sb"

compile() {
  nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -j 1 -num-threads 1 -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk" \
    -module-cache-path "$out/module-cache" "$@"
}

# The exact TrackPreferences struct the players read the setting through; the rest of that file needs app-only
# logging types.
python3 - "$out/TrackPreferences.swift" <<'PY'
from pathlib import Path
import sys

source = Path("app/Sources/Player/TrackPreferences.swift").read_text(encoding="utf-8")
start = "\nstruct TrackPreferences: Equatable {\n"
if source.count(start) != 1:
    raise SystemExit("TrackPreferences source fence changed")
first = source.index(start) + 1
end = source.index("\n}\n", first) + 3
Path(sys.argv[1]).write_text("import Foundation\n\n" + source[first:end], encoding="utf-8")
PY

# The candidate lists of design S4 (task A8) as the players hold them: the exact AddonSubtitle struct and the
# exact PooledSubtitle struct (inside its client's namespace); the rest of both files needs app-only types.
python3 - "$out/CandidateLists.swift" <<'PY'
from pathlib import Path
import sys

addons = Path("app/SourcesShared/SubtitleAddons.swift").read_text(encoding="utf-8")
start = "\nstruct AddonSubtitle: Identifiable, Equatable, Sendable {\n"
if addons.count(start) != 1:
    raise SystemExit("AddonSubtitle source fence changed")
first = addons.index(start) + 1
addon = addons[first:addons.index("\n}\n", first) + 3]
pool = Path("app/SourcesShared/SubtitlePoolClient.swift").read_text(encoding="utf-8")
start = "\n    struct PooledSubtitle: Identifiable, Equatable, Sendable {\n"
if pool.count(start) != 1:
    raise SystemExit("PooledSubtitle source fence changed")
first = pool.index(start) + 1
pooled = pool[first:pool.index("\n    }\n", first) + 7]
Path(sys.argv[1]).write_text("import Foundation\n\n" + addon + "\nenum SubtitlePoolClient {\n" + pooled + "}\n",
                             encoding="utf-8")
PY

# Exercise the same optimization boundary as the tvOS release build. In Swift 6.3.3 the
# ownership verifier crashed during optimized compilation of the coordinator's resetFailed().
compile -O -whole-module-optimization "$out/engine-double.swift" \
  app/SourcesShared/SubtitleReferenceNativeQuery.swift \
  app/SourcesShared/SubtitleTimingContract.swift \
  app/SourcesShared/SubtitleReleaseFingerprint.swift \
  app/SourcesShared/SubtitleTimingMath.swift \
  app/SourcesShared/SubtitleTimingState.swift \
  app/SourcesShared/SubtitleTimingSeam.swift \
  app/Sources/Player/SubtitleTimingScope.swift \
  app/Sources/Player/SubtitleOffsetMemory.swift \
  app/SourcesShared/SubtitleTimingMemory.swift \
  app/SourcesShared/SubtitleTimingTools.swift \
  app/SourcesShared/SubtitleTimingPlayerPort.swift \
  app/SourcesShared/SubtitleTimingCoordinatorSupport.swift \
  app/SourcesShared/SubtitleTimingCoordinator.swift \
  app/SourcesShared/SubtitleCandidateFallback.swift \
  "$out/TrackPreferences.swift" \
  "$out/CandidateLists.swift" \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/Tests/SubtitleTimingCoordinatorTests.swift \
  app/Tests/SubtitleTimingToolCoordinatorTests.swift \
  app/Tests/SubtitleTimingCoordinatorLifecycleTests.swift \
  app/Tests/SubtitleTimingSettingTests.swift \
  app/Tests/SubtitleCandidateFallbackTests.swift -o "$out/coordinator-tests"
# Prepared timing files go to a temporary folder inside this runner's build folder, never the user's own.
mkdir -p "$out/coordinator-tmp"
TMPDIR="$PWD/$out/coordinator-tmp" SUBTITLE_TIMING_SURFACE_DEFAULTS="$PWD/$out/surface-defaults" \
  /usr/bin/sandbox-exec -f "$out/deny-network.sb" "$out/coordinator-tests"

compile app/Tests/SubtitleTimingSurfaceContractTests.swift -o "$out/surface-contract"
"$out/surface-contract"

# The exact parser span the add-on file runner reads; no parser is reimplemented for the test.
python3 - "$out/SubtitleParser.swift" <<'PY'
from pathlib import Path
import sys

source = Path("app/Sources/Player/SubtitleCueRenderer.swift").read_bytes()
start = b"enum SubtitleFileBudget {\n"
end = b"\n/// Downloads external subtitle bytes"
if source.count(start) != 1 or source.count(end) != 1:
    raise SystemExit("Subtitle parser source fences changed")
first = source.index(start)
Path(sys.argv[1]).write_bytes(b"import Foundation\n\n" + source[first:source.index(end, first)] + b"\n")
PY
compile app/SourcesShared/AddonPairingProtocol.swift \
  app/SourcesShared/VortXEdgeAuth.swift \
  app/SourcesShared/SubtitleRequestMetadata.swift \
  app/SourcesShared/AddonURLGuard.swift \
  app/SourcesShared/SubtitleAddons.swift \
  app/Tests/AddonSubtitleFileClientFixtures.swift \
  app/Sources/Player/PlainCaptionText.swift \
  "$out/SubtitleParser.swift" \
  app/SourcesShared/AddonSubtitleFileClient.swift \
  app/SourcesShared/PooledSubtitleSelectionPolicy.swift \
  "$out/engine-double.swift" \
  app/SourcesShared/SubtitleReferenceNativeQuery.swift \
  app/SourcesShared/SubtitleTimingContract.swift \
  app/SourcesShared/SubtitleTimingMath.swift \
  app/SourcesShared/ViewerSubtitleFile.swift \
  app/SourcesiOS/DownloadSubtitleFile.swift \
  app/Sources/Player/ViewerSubtitleDropCopy.swift \
  app/Tests/ViewerSubtitleFileTests.swift -o "$out/viewer-file-tests"
mkdir -p "$out/tmp"
TMPDIR="$PWD/$out/tmp" /usr/bin/sandbox-exec -f "$out/deny-network.sb" "$out/viewer-file-tests"

# The Apple TV line picker's remote, VoiceOver and keyboard search over the real picker, and the player's wiring.
compile "$out/engine-double.swift" \
  app/SourcesShared/SubtitleReferenceNativeQuery.swift \
  app/SourcesShared/SubtitleTimingContract.swift \
  app/SourcesShared/SubtitleTimingMath.swift \
  app/SourcesShared/SubtitleTimingState.swift \
  app/SourcesShared/SubtitleTimingTools.swift \
  app/Sources/Player/SubtitleLinePickerRemote.swift \
  app/Tests/SubtitleLinePickerRemoteTests.swift -o "$out/line-picker-remote-tests"
"$out/line-picker-remote-tests"

python3 -m unittest scripts/tests/test_subtitle_timing_twins.py
echo "subtitle timing surface: PASS"
