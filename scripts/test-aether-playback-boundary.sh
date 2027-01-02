#!/usr/bin/env bash
# Complete app adapters with synthetic collaborators; no app, account or network operation.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
# Keep the ordinary project and the local decoder experiment separate.
ruby --disable-gems -ryaml <<'RUBY'
spec = YAML.safe_load(File.read("app/project.yml"))
approved = %w[DolbyVisionFelCurves DolbyVisionStillReshaping DTSXObjectAudio DualLayerDolbyVision]
abort("Unexpected shipping Aether components") unless spec.dig("packages", "AetherEngine", "traits") == approved
abort("Optional decoder cannot be part of the ordinary project") if spec["packages"].key?("LibTrueHD")
lab = YAML.safe_load(File.read("app/project-aether-lab.yml"))
abort("Experiment must be standalone and Debug only") unless lab["name"] == "VortXAetherLab" && !lab.key?("include") && lab["configs"] == {"Debug" => "debug"}
abort("Experiment must contain only a decoder framework") unless lab["targets"].keys == ["VortXAetherKit"]
kit = lab["targets"]["VortXAetherKit"]
%w[type platform supportedDestinations sources dependencies].each do |key|
  abort("Lab kit mismatch in #{key}") unless kit[key] == spec.dig("targets", "VortXAetherKit", key)
end
abort("Experiment must stay unsigned and isolated") unless kit["type"] == "framework" &&
  kit.dig("settings", "base", "CODE_SIGNING_ALLOWED") == "NO" &&
  kit.dig("settings", "base", "SKIP_INSTALL") == "YES" &&
  kit.dig("settings", "base", "PRODUCT_BUNDLE_IDENTIFIER") == "tv.vortx.lab.aetherkit"
abort("Unexpected experiment package list") unless lab["packages"].keys.sort == %w[AetherEngine FFmpegBuild LibDovi LibTrueHD SMBClient]
%w[FFmpegBuild LibDovi SMBClient].each do |key|
  abort("Unexpected lab pin for #{key}") unless lab.dig("packages", key) == spec.dig("packages", key)
end
optional = approved + %w[TrueHDObjectAudio]
abort("Unexpected optional decoders") unless lab.dig("packages", "AetherEngine") == spec.dig("packages", "AetherEngine").merge("traits" => optional)
abort("Unexpected TrueHD dependency") unless lab.dig("packages", "LibTrueHD") == {
  "url" => "https://github.com/superuser404notfound/LibTrueHD", "exactVersion" => "3.2.1"
}
RUBY
build_dir="$repo_root/app/build/aether-playback-boundary"
mkdir -p "$build_dir"
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library -D VORTX_AETHER_ENGINE \
  app/SourcesAetherBridge/VortXAetherBridging.swift \
  app/Sources/Player/PlaybackMetadataFacts.swift app/Sources/Player/PlaybackInfo.swift \
  app/Sources/Player/AetherEngine/AetherPlaybackTrace.swift \
  app/Sources/Player/AetherEngine/AetherEngineController.swift \
  app/Tests/AetherSubtitleControllerFixtures.swift \
  app/Tests/AetherEngineControllerBehaviorTests.swift -o "$build_dir/controller-behavior"
"$build_dir/controller-behavior"
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library app/SourcesAetherBridge/VortXAetherBridging.swift \
  app/SourcesAetherKit/VortXAetherBridgePlayer.swift \
  app/Tests/AetherBridgeWorkOwnershipTests.swift -o "$build_dir/bridge-ownership"
"$build_dir/bridge-ownership"
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library -D VORTX_AETHER_ENGINE \
  app/SourcesAetherBridge/VortXAetherBridging.swift \
  app/Sources/Player/PlaybackMetadataFacts.swift app/Sources/Player/PlaybackInfo.swift \
  app/Sources/Player/AetherEngine/AetherPlaybackTrace.swift \
  app/Sources/Player/AetherEngine/AetherEngineController.swift \
  app/Tests/AetherSubtitleControllerFixtures.swift \
  app/SourcesAetherKit/VortXAetherBridgePlayer.swift \
  app/Tests/AetherLoadCallbackIsolationTests.swift -o "$build_dir/callback-isolation"
"$build_dir/callback-isolation"
# Test-only upstream module; never part of any application target or release input.
observation_dir="$build_dir/observation"
mkdir -p "$observation_dir"
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library -emit-library -emit-module -module-name AetherEngine \
  app/Tests/AetherEngineObservationStub.swift \
  -emit-module-path "$observation_dir/AetherEngine.swiftmodule" -o "$observation_dir/libAetherEngine.dylib"
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library -I "$observation_dir" -L "$observation_dir" -lAetherEngine \
  -Xlinker -rpath -Xlinker "$observation_dir" \
  app/Sources/Player/PlainCaptionText.swift \
  app/SourcesAetherBridge/VortXAetherBridging.swift app/SourcesAetherKit/VortXAetherPlayer.swift \
  app/Tests/AetherPlayerObservationTests.swift -o "$observation_dir/player-observation"
"$observation_dir/player-observation"
# Combine the actual TV selection gate with the complete app adapters and synthetic SDK.
# Reuse the callback fixture's app collaborators, omitting its fake player and preferences.
{
  sed -n '1,/^struct VortXAetherTrack {/ { /^struct VortXAetherTrack {/d; /^@MainActor enum UserDefaults {/,/^}/d; p; }' \
    app/Tests/AetherLoadCallbackIsolationTests.swift
  echo 'extension AetherTVTrackPublicationTests { func publishTrackDecisions() {'
  sed -n '/^            let firstAutomaticTrackPass = /,/^            if isCurrentLiveStream, let loadToken, callbackBelongsToCommittedMedia(loadToken) {/ { /^            if isCurrentLiveStream, let loadToken, callbackBelongsToCommittedMedia(loadToken) {/!p; }' \
    app/SourcesTV/TVPlayerView.swift
  echo '} }'
} > "$observation_dir/tv-tracks.swift"
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library -D VORTX_AETHER_ENGINE -I "$observation_dir" -L "$observation_dir" -lAetherEngine \
  -Xlinker -rpath -Xlinker "$observation_dir" \
  app/SourcesAetherBridge/VortXAetherBridging.swift app/SourcesAetherKit/VortXAetherPlayer.swift \
  app/Sources/Player/PlainCaptionText.swift \
  app/SourcesAetherKit/VortXAetherBridgePlayer.swift app/Sources/Player/PlaybackMetadataFacts.swift \
  app/Sources/Player/PlaybackInfo.swift app/Sources/Player/AetherEngine/AetherPlaybackTrace.swift \
  app/Sources/Player/AetherEngine/AetherEngineController.swift app/Tests/AetherSubtitleControllerFixtures.swift \
  "$observation_dir/tv-tracks.swift" app/Tests/AetherTVTrackPublicationTests.swift -o "$observation_dir/tv-tracks"
"$observation_dir/tv-tracks"
# Skip intro, skip credits and chapter jumps aim at a marked boundary, so they ask for an exact landing
# (AetherEngine's seek(to:exact:)); scrubbing keeps the fast keyframe seek. The policy runs against the
# real segment model, and both player chromes must route every absolute seek through it.
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1 \
  -parse-as-library app/Sources/Player/SkipSegments.swift app/Sources/Player/PlayerSeekPrecision.swift \
  app/Tests/PlayerSeekPrecisionTests.swift -o "$build_dir/seek-precision"
"$build_dir/seek-precision"
python3 - <<'PY'
from pathlib import Path

def body(source, anchor):
    start = source.index(anchor)
    index = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += {'{': 1, '}': -1}.get(source[index], 0)
        index += 1
    return source[start:index]

routing = ('        if PlayerSeekPrecision.landsExactly(reason: reason) {\n'
           '            coordinator.player?.seekExactly(to: target)\n'
           '        } else {\n'
           '            coordinator.player?.seek(to: target)\n'
           '        }\n')
chromes = {
    'app/SourcesTV/TVPlayerView.swift': [
        'issueSeek(to: segment.end, reason: "skip")', 'issueSeek(to: target, reason: "automatic-skip")',
        'issueSeek(to: ch.start, reason: "chapter")', 'issueSeek(to: scrubTarget, reason: "scrub")'],
    'app/Sources/PlayerScreen.swift': [
        'issueSeek(to: segment.end, reason: "skip-\\(segment.kind.rawValue)")',
        'issueSeek(to: target, reason: "automatic-skip")', 'issueSeek(to: ch.start, reason: "chapter")',
        'issueSeek(to: target, reason: "scrub")', 'seek(previous, "chapter-previous")', 'seek(next, "chapter-next")'],
}
for path, calls in chromes.items():
    source = Path(path).read_text()
    issue = body(source, '    private func issueSeek(to target: Double, reason: String) {')
    assert issue.index('let handlerStart') < issue.index('noteSeekInput(reason, since: handlerStart)') < issue.index(routing)
    assert issue.count(routing) == 1, f'{path}: issueSeek must pick the exact seek from the shared policy'
    assert issue.count('coordinator.player?.seek') == 2, f'{path}: issueSeek issues exactly one engine seek per branch'
    for call in calls:
        assert call in source, f'{path}: {call} must keep its reason so the policy sees it'

engine = Path('app/Sources/Player/PlayerEngine.swift').read_text()
protocol = body(engine, 'protocol PlayerEngine: AnyObject {')
assert '    func seekExactly(to seconds: Double)\n' in protocol, 'seekExactly is a dynamically dispatched requirement'
assert '    func seekExactly(to seconds: Double) { seek(to: seconds) }\n' in engine, \
    'engines without a keyframe-snapping route keep their ordinary seek'
for path in ['app/Sources/Player/MPVMetalViewController.swift', 'app/Sources/Player/AVPlayerEngine.swift']:
    assert 'seekExactly' not in Path(path).read_text(), f'{path}: the libmpv and AVPlayer lanes stay unchanged'
controller = Path('app/Sources/Player/AetherEngine/AetherEngineController.swift').read_text()
assert 'func seekExactly(to seconds: Double) { seek(to: seconds, exact: true) }' in controller
print('PASS skip and chapter jumps route to the exact seek on both chromes; scrubbing and other lanes unchanged')
PY
