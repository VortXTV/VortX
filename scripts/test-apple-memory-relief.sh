#!/usr/bin/env bash
# When the player gives video memory back on Apple devices.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${MEMORY_RELIEF_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out="$(mktemp -d "$root/memory-relief.XXXXXX")"
trap 'rm -rf "$out"' EXIT
swiftc -strict-concurrency=complete -warnings-as-errors -parse-as-library -module-cache-path "$root/cache" \
    app/Sources/Player/{CacheShedPolicy,TVOSProactiveMemoryPressurePolicy}.swift \
    app/Tests/CacheShedPolicyTests.swift -o "$out/shed"
"$out/shed"
python3 - <<'WIRING'
from pathlib import Path
player = Path("app/Sources/Player/MPVMetalViewController.swift").read_text()
sampler = player.split("private func evaluateProactiveMemoryPressure()", 1)[1].split("private func updateCapturePipeline()", 1)[0]
assert "shouldRelieveInPlace(" in sampler and "flushInFlight: cacheFlushFlight.current != nil" in sampler
assert "!startMuted" in sampler.split("shouldRelieveInPlace(", 1)[0], "decorative previews must stay outside"
warning = player.split("private func shedForMemoryPressure()", 1)[1].split("maybeScheduleProactiveMemoryCheck", 1)[0]
flush = warning.index("flushDemuxerCachePreservingPosition(")
assert flush < warning.index("if flushDisposition.freesMemory") < warning.index("hasFlushedInBandSinceHeadroomRecovered = true")
print("PASS a skipped flush never counts, and the sampler answers memory that keeps falling")
WIRING
