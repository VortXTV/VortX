#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d app/build/player-diagnostic.XXXXXX)
trap 'rm -f "$work/Test.swift" "$work/check"; rmdir "$work"' EXIT
{
  cat <<'SWIFT'
@MainActor protocol PlayerEngine: AnyObject {}
final class AVPlayerEngineController: PlayerEngine {}
final class MPVMetalViewController: PlayerEngine {}
#if VORTX_AETHER_ENGINE
final class AetherEngineController: PlayerEngine {}
#endif
final class OtherEngine: PlayerEngine {}
extension PlayerEngine {
SWIFT
  sed -n '/^    var diagnosticLane: String {/,/^    }/p' app/Sources/Player/PlayerEngine.swift
  cat <<'SWIFT'
}
@main struct Check {
    @MainActor static func main() {
        var player: (any PlayerEngine)?
        func lane() -> String { player?.diagnosticLane ?? "unknown" }
        precondition(lane() == "unknown")
        player = AVPlayerEngineController()
        precondition(lane() == "avplayer")
        #if VORTX_AETHER_ENGINE
        player = AetherEngineController()
        precondition(lane() == "aether")
        #endif
        player = MPVMetalViewController()
        precondition(lane() == "libmpv")
        player = OtherEngine()
        precondition(lane() == "unknown")
        print("PASS mounted player, fallback and unknown diagnostics")
    }
}
SWIFT
} > "$work/Test.swift"
for flag in VORTX_AETHER_ENGINE NO_AETHER; do
  swiftc -parse-as-library -swift-version 6 -warnings-as-errors -D "$flag" \
    "$work/Test.swift" -o "$work/check"
  "$work/check"
done
for screen in app/Sources/PlayerScreen.swift app/SourcesTV/TVPlayerView.swift; do
  grep -A 3 'format: "first frame position=' "$screen" | grep -Fq 'coordinator.player?.diagnosticLane'
  grep -Fq 'engine: coordinator.player?.diagnosticLane' "$screen"
  grep -Fq 'let engine = player.diagnosticLane' "$screen"
  grep -F 'capture at ' "$screen" | grep -Fq 'timed out' || { echo "FAIL $screen should only report the observed timeout"; exit 1; }
done
grep -Fq 'let resumeLane = coordinator.player?.diagnosticLane' app/SourcesTV/TVPlayerView.swift
echo "PASS first frame, skip editor, capture and TV resume report the mounted engine"
