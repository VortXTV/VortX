#!/usr/bin/env bash
# Subtitle timing surfaces (design section 7, tasks A5 to A7).
#
# 1. The timing coordinator against a fake player: the real adapter, contract, math, machine, seam, scope,
#    saved timings and hand tools, compiled with app/SourcesShared/SubtitleTimingCoordinator.swift (and its
#    port and support files) and app/Tests/SubtitleTimingCoordinatorTests.swift plus
#    app/Tests/SubtitleTimingToolCoordinatorTests.swift, run under a network-denying sandbox with a private
#    defaults file inside this runner's temporary build folder.
# 2. The source contract of both player surfaces (app/Tests/SubtitleTimingSurfaceContractTests.swift).
# 3. The twins check (scripts/tests/test_subtitle_timing_twins.py).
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

compile "$out/engine-double.swift" \
  app/SourcesShared/SubtitleReferenceNativeQuery.swift \
  app/SourcesShared/SubtitleTimingContract.swift \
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
  app/Tests/SubtitleTimingCoordinatorTests.swift \
  app/Tests/SubtitleTimingToolCoordinatorTests.swift -o "$out/coordinator-tests"
SUBTITLE_TIMING_SURFACE_DEFAULTS="$PWD/$out/surface-defaults" \
  /usr/bin/sandbox-exec -f "$out/deny-network.sb" "$out/coordinator-tests"

compile app/Tests/SubtitleTimingSurfaceContractTests.swift -o "$out/surface-contract"
"$out/surface-contract"

python3 -m unittest scripts/tests/test_subtitle_timing_twins.py
echo "subtitle timing surface: PASS"
